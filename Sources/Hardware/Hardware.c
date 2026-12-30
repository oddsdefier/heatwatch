#include "Hardware.h"
#include <IOKit/IOKitLib.h>
#include <CoreFoundation/CoreFoundation.h>
#include <dlfcn.h>
#include <libproc.h>
#include <sys/resource.h>
#include <sys/sysctl.h>
#include <mach/mach_time.h>
#include <signal.h>
#include <unistd.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <spawn.h>
#include <sys/wait.h>
#include <time.h>
#include <limits.h>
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
    Message in, out;
    memset(&in, 0, sizeof(in));
    in.key = fourcc(key);
    in.command = 9;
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
            /* Cache negative result only for explicit KeyNotFound or invalid descriptor on a successful reply. */
            if ((status == 0 && out.result == 0x84)
                || (status == 1 && (out.info.size == 0 || out.info.size > 32))) {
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
        if (CFGetTypeID(is_charging) == CFBooleanGetTypeID()) {
            charging = CFBooleanGetValue(is_charging) ? 1 : 0;
        } else if (CFGetTypeID(is_charging) == CFNumberGetTypeID()) {
            int raw = 0;
            if (CFNumberGetValue(is_charging, kCFNumberIntType, &raw)) {
                charging = raw ? 1 : 0;
            }
        }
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

/* IOReport has no public header. Resolve it at run time so a missing symbol only hides the clock. */
typedef struct {
    CFDictionaryRef (*copy_channels)(CFStringRef, CFStringRef, uint64_t, uint64_t, uint64_t);
    CFTypeRef (*subscribe)(void *, CFMutableDictionaryRef, CFMutableDictionaryRef *, uint64_t, CFTypeRef);
    CFDictionaryRef (*sample)(CFTypeRef, CFMutableDictionaryRef, CFTypeRef);
    CFDictionaryRef (*delta)(CFDictionaryRef, CFDictionaryRef, CFTypeRef);
    int (*state_count)(CFDictionaryRef);
    CFStringRef (*state_name)(CFDictionaryRef, int);
    int64_t (*residency)(CFDictionaryRef, int);
    CFStringRef (*channel_name)(CFDictionaryRef);
} IOReportAPI;

struct HWClock {
    void *library;
    IOReportAPI api;
    CFTypeRef subscription;
    CFMutableDictionaryRef channels;
    CFDictionaryRef previous;
    CFDataRef efficiency_table;
    CFDataRef performance_table;
};

enum { CLOCK_ENTRY_SIZE = 8 };

double hw_decode_clock_mhz(const uint8_t *table, size_t size, int index) {
    if (!table || index < 0 || ((size_t)index + 1) * CLOCK_ENTRY_SIZE > size) return NAN;
    uint32_t raw = 0;
    memcpy(&raw, table + (size_t)index * CLOCK_ENTRY_SIZE, sizeof(raw));
    /* Older chips store Hz. Newer chips store kHz. */
    double mhz = raw >= 100000000U ? raw / 1e6 : raw / 1e3;
    return mhz >= 100 && mhz <= 10000 ? mhz : NAN;
}

static int load_symbol(void *library, const char *name, void *dst, size_t size) {
    void *sym = dlsym(library, name);
    if (!sym) return 0;
    memcpy(dst, &sym, size);
    return 1;
}

static int load_ioreport(void *library, IOReportAPI *api) {
    _Static_assert(sizeof(void *) == sizeof(api->copy_channels), "Function pointer size mismatch");
    return load_symbol(library, "IOReportCopyChannelsInGroup", &api->copy_channels, sizeof(api->copy_channels))
        && load_symbol(library, "IOReportCreateSubscription", &api->subscribe, sizeof(api->subscribe))
        && load_symbol(library, "IOReportCreateSamples", &api->sample, sizeof(api->sample))
        && load_symbol(library, "IOReportCreateSamplesDelta", &api->delta, sizeof(api->delta))
        && load_symbol(library, "IOReportStateGetCount", &api->state_count, sizeof(api->state_count))
        && load_symbol(library, "IOReportStateGetNameForIndex", &api->state_name, sizeof(api->state_name))
        && load_symbol(library, "IOReportStateGetResidency", &api->residency, sizeof(api->residency))
        && load_symbol(library, "IOReportChannelGetChannelName", &api->channel_name, sizeof(api->channel_name));
}

static CFDataRef copy_clock_table(io_service_t service, CFStringRef key) {
    CFTypeRef value = IORegistryEntryCreateCFProperty(service, key, kCFAllocatorDefault, 0);
    if (value && CFGetTypeID(value) == CFDataGetTypeID()) return value;
    if (value) CFRelease(value);
    return NULL;
}

HWClock *hw_clock_open(void) {
    HWClock *clock = calloc(1, sizeof(*clock));
    if (!clock) return NULL;
    clock->library = dlopen("/usr/lib/libIOReport.dylib", RTLD_LAZY | RTLD_LOCAL);
    if (!clock->library || !load_ioreport(clock->library, &clock->api)) goto fail;

    io_service_t pmgr = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceNameMatching("pmgr"));
    if (!pmgr) goto fail;
    clock->efficiency_table = copy_clock_table(pmgr, CFSTR("voltage-states1-sram"));
    clock->performance_table = copy_clock_table(pmgr, CFSTR("voltage-states5-sram"));
    IOObjectRelease(pmgr);
    if (!clock->efficiency_table || !clock->performance_table) goto fail;

    CFDictionaryRef found = clock->api.copy_channels(
        CFSTR("CPU Stats"), CFSTR("CPU Core Performance States"), 0, 0, 0);
    if (!found) goto fail;
    CFMutableDictionaryRef wanted = CFDictionaryCreateMutableCopy(kCFAllocatorDefault, 0, found);
    CFRelease(found);
    if (!wanted) goto fail;
    clock->subscription = clock->api.subscribe(NULL, wanted, &clock->channels, 0, NULL);
    CFRelease(wanted);
    if (!clock->subscription || !clock->channels) goto fail;
    return clock;

fail:
    hw_clock_close(clock);
    return NULL;
}

void hw_clock_close(HWClock *clock) {
    if (!clock) return;
    if (clock->previous) CFRelease(clock->previous);
    if (clock->channels) CFRelease(clock->channels);
    if (clock->subscription) CFRelease(clock->subscription);
    if (clock->efficiency_table) CFRelease(clock->efficiency_table);
    if (clock->performance_table) CFRelease(clock->performance_table);
    if (clock->library) dlclose(clock->library);
    free(clock);
}

/* Adds one core's active time. Returns 0 if its states do not match a known clock table. */
static int add_core_clock(const HWClock *clock, CFDictionaryRef core, double *weighted, double *active) {
    char name[64] = "";
    CFStringRef label = clock->api.channel_name(core);
    if (!label || CFGetTypeID(label) != CFStringGetTypeID()
        || !CFStringGetCString(label, name, sizeof(name), kCFStringEncodingUTF8)) {
        return 0;
    }
    CFDataRef table = strstr(name, "ECPU") ? clock->efficiency_table
        : strstr(name, "PCPU") ? clock->performance_table : NULL;
    if (!table) return 0;
    CFIndex len = CFDataGetLength(table);
    const uint8_t *bytes = CFDataGetBytePtr(table);
    if (len <= 0 || !bytes) return 0;
    size_t size = (size_t)len;
    int step = 0;
    int count = clock->api.state_count(core);
    for (int i = 0; i < count; i++) {
        char state[32] = "";
        CFStringRef state_label = clock->api.state_name(core, i);
        if (!state_label || CFGetTypeID(state_label) != CFStringGetTypeID()
            || !CFStringGetCString(state_label, state, sizeof(state), kCFStringEncodingUTF8)) {
            return 0;
        }
        if (state[0] != 'V') continue; /* IDLE, DOWN, and OFF have no clock. */
        int64_t time = clock->api.residency(core, i);
        double mhz = hw_decode_clock_mhz(bytes, size, step++);
        if (isnan(mhz)) return 0;
        if (time > 0) {
            *weighted += mhz * (double)time;
            *active += (double)time;
        }
    }
    return step > 0 && (size_t)step * CLOCK_ENTRY_SIZE == size;
}

double hw_clock_mhz(HWClock *clock) {
    if (!clock) return NAN;
    CFDictionaryRef current = clock->api.sample(clock->subscription, clock->channels, NULL);
    CFDictionaryRef previous = clock->previous;
    clock->previous = current;
    CFDictionaryRef delta = current && previous ? clock->api.delta(previous, current, NULL) : NULL;
    if (previous) CFRelease(previous);
    if (!delta) return NAN;

    double weighted = 0, active = 0;
    int valid = 0;
    CFTypeRef cores = CFDictionaryGetValue(delta, CFSTR("IOReportChannels"));
    if (cores && CFGetTypeID(cores) == CFArrayGetTypeID()) {
        CFIndex count = CFArrayGetCount(cores);
        valid = count > 0;
        for (CFIndex i = 0; valid && i < count; i++) {
            CFTypeRef elem = CFArrayGetValueAtIndex(cores, i);
            if (!elem || CFGetTypeID(elem) != CFDictionaryGetTypeID()) {
                valid = 0;
                break;
            }
            valid = add_core_clock(clock, (CFDictionaryRef)elem, &weighted, &active);
        }
    }
    CFRelease(delta);
    if (!valid || !(active > 0) || !isfinite(active)) return NAN;
    double mean = weighted / active;
    return isfinite(mean) ? mean : NAN;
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
    if (sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, NULL, 0) != 0
        || size != sizeof(level)) {
        return -1;
    }
    if (level == 1 || level == 2 || level == 4) return level;
    return -1;
}

static int32_t read_sysctl_i32(const char *name) {
    int32_t val = 0;
    size_t size = sizeof(val);
    if (sysctlbyname(name, &val, &size, NULL, 0) != 0 || size != sizeof(val) || val < 0) return 0;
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

static uint64_t add_u64_sat(uint64_t a, uint64_t b) {
    return a > UINT64_MAX - b ? UINT64_MAX : a + b;
}

static int list_all_pids(pid_t **out_pids) {
    *out_pids = NULL;
    enum { MaxPidCapacity = 1048576 };
    _Static_assert(MaxPidCapacity <= INT_MAX / (int)sizeof(pid_t), "PID buffer size overflow");
    int estimate = proc_listallpids(NULL, 0);
    if (estimate <= 0 || estimate > MaxPidCapacity - 256) return -1;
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
        if (attempt == 3 || capacity >= MaxPidCapacity) { free(pids); return -1; }
        capacity = capacity > MaxPidCapacity / 2 ? MaxPidCapacity : capacity * 2;
    }
    *out_pids = pids;
    return count;
}

static uint64_t bsd_birth(const struct proc_bsdinfo *bsd) {
    return bsd->pbi_start_tvsec * 1000000ULL + (bsd->pbi_start_tvusec & 0xFFFFFFFFULL);
}

typedef struct {
    int32_t pid;
    uint64_t gpu_ns;
} HWGPUClientEntry;

static int parse_creator_pid(CFStringRef creator, int32_t *pid_out) {
    if (!creator || CFGetTypeID(creator) != CFStringGetTypeID()) return 0;
    CFIndex total = CFStringGetLength(creator);
    if (total < 5) return 0;
    CFIndex prefix_len = total > 31 ? 31 : total;
    uint8_t buf[32];
    CFIndex used = 0;
    if (CFStringGetBytes(creator, CFRangeMake(0, prefix_len), kCFStringEncodingUTF8, 0, false,
                         buf, (CFIndex)(sizeof(buf) - 1), &used) <= 0 || used < 5) {
        return 0;
    }
    buf[used] = '\0';
    if (strncmp((const char *)buf, "pid ", 4) != 0 || buf[4] < '0' || buf[4] > '9') return 0;
    errno = 0;
    char *end = NULL;
    long val = strtol((const char *)buf + 4, &end, 10);
    if (errno == ERANGE || end == (const char *)buf + 4 || val <= 0 || val > INT32_MAX) return 0;
    if (*end != ',' && *end != ' ' && *end != '\0') return 0;
    *pid_out = (int32_t)val;
    return 1;
}

static int cf_to_u64(CFTypeRef value, uint64_t *out) {
    if (!value || CFGetTypeID(value) != CFNumberGetTypeID()) return 0;
    int64_t signed_val = 0;
    if (!CFNumberGetValue(value, kCFNumberSInt64Type, &signed_val) || signed_val < 0) return 0;
    *out = (uint64_t)signed_val;
    return 1;
}

/* Scans public IOAccelerator user clients without root to attribute accumulated GPU nanoseconds per PID. */
static int collect_gpu_clients(HWGPUClientEntry **out_entries) {
    *out_entries = NULL;
    io_iterator_t iterator = 0;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &iterator) != KERN_SUCCESS) {
        return 0;
    }
    int capacity = 64;
    int used = 0;
    HWGPUClientEntry *entries = calloc((size_t)capacity, sizeof(*entries));
    if (!entries) {
        IOObjectRelease(iterator);
        return 0;
    }
    io_service_t accelerator;
    while ((accelerator = IOIteratorNext(iterator))) {
        io_iterator_t children = 0;
        if (IORegistryEntryGetChildIterator(accelerator, kIOServicePlane, &children) == KERN_SUCCESS) {
            io_registry_entry_t child;
            while ((child = IOIteratorNext(children))) {
                CFTypeRef creator = IORegistryEntryCreateCFProperty(child, CFSTR("IOUserClientCreator"), kCFAllocatorDefault, 0);
                CFTypeRef usage = IORegistryEntryCreateCFProperty(child, CFSTR("AppUsage"), kCFAllocatorDefault, 0);
                IOObjectRelease(child);
                int32_t pid = 0;
                if (creator && parse_creator_pid((CFStringRef)creator, &pid) && usage && CFGetTypeID(usage) == CFArrayGetTypeID()) {
                    CFArrayRef array = (CFArrayRef)usage;
                    CFIndex count = CFArrayGetCount(array);
                    uint64_t total_ns = 0;
                    int has_entry = 0;
                    for (CFIndex i = 0; i < count; i++) {
                        CFTypeRef elem = CFArrayGetValueAtIndex(array, i);
                        if (!elem || CFGetTypeID(elem) != CFDictionaryGetTypeID()) continue;
                        has_entry = 1;
                        CFTypeRef t = CFDictionaryGetValue((CFDictionaryRef)elem, CFSTR("accumulatedGPUTime"));
                        uint64_t gpu_time = 0;
                        if (cf_to_u64(t, &gpu_time)) {
                            total_ns = add_u64_sat(total_ns, gpu_time);
                        }
                    }
                    if (has_entry || total_ns > 0) {
                        int merged = 0;
                        for (int k = 0; k < used; k++) {
                            if (entries[k].pid == pid) {
                                entries[k].gpu_ns = add_u64_sat(entries[k].gpu_ns, total_ns);
                                merged = 1;
                                break;
                            }
                        }
                        if (!merged) {
                            if (used >= capacity) {
                                if (capacity > INT_MAX / 2
                                    || (size_t)capacity > SIZE_MAX / (2 * sizeof(*entries))) {
                                    if (creator) CFRelease(creator);
                                    if (usage) CFRelease(usage);
                                    continue;
                                }
                                int next_cap = capacity * 2;
                                HWGPUClientEntry *grown = realloc(entries, (size_t)next_cap * sizeof(*entries));
                                if (!grown) {
                                    if (creator) CFRelease(creator);
                                    if (usage) CFRelease(usage);
                                    continue;
                                }
                                entries = grown;
                                capacity = next_cap;
                            }
                            entries[used].pid = pid;
                            entries[used].gpu_ns = total_ns;
                            used++;
                        }
                    }
                }
                if (creator) CFRelease(creator);
                if (usage) CFRelease(usage);
            }
            IOObjectRelease(children);
        }
        IOObjectRelease(accelerator);
    }
    IOObjectRelease(iterator);
    if (used == 0) {
        free(entries);
        return 0;
    }
    *out_entries = entries;
    return used;
}

static uint64_t fnv1a(uint64_t hash, const char *text, size_t limit) {
    for (size_t i = 0; i < limit && text[i]; i++)
        hash = (hash ^ (uint8_t)text[i]) * 1099511628211ULL;
    return hash;
}

/* These runtimes hide the script name, because every script shares one executable. */
static int is_shared_runtime(const struct proc_bsdinfo *bsd) {
    return strcmp(bsd->pbi_comm, "node") == 0 || strcmp(bsd->pbi_comm, "bun") == 0
        || strcmp(bsd->pbi_comm, "deno") == 0 || strncasecmp(bsd->pbi_comm, "python", 6) == 0;
}

static int runtime_title(pid_t pid, const struct proc_bsdinfo *bsd, char *buffer, uint32_t size) {
    if (!buffer || size == 0) return 0;
    buffer[0] = 0;
    if (!is_shared_runtime(bsd)) return 0;
    uint64_t main_thread = 0; /* The kernel lists the main thread first. */
    struct proc_threadinfo thread = {0};
    if (proc_pidinfo(pid, PROC_PIDLISTTHREADS, 0, &main_thread, (int)sizeof(main_thread)) < (int)sizeof(main_thread)
        || proc_pidinfo(pid, PROC_PIDTHREADINFO, main_thread, &thread, (int)sizeof(thread)) != (int)sizeof(thread))
        return 0;
    thread.pth_name[sizeof(thread.pth_name) - 1] = 0;
    size_t copied = strlcpy(buffer, thread.pth_name, size);
    return (int)(copied >= size ? size - 1 : copied);
}

/* The kernel replaces the command name on exec. A script sets its title after it starts. */
static uint64_t image_tag(pid_t pid, const struct proc_bsdinfo *bsd) {
    char title[MAXTHREADNAMESIZE];
    runtime_title(pid, bsd, title, sizeof(title));
    uint64_t hash = fnv1a(14695981039346656037ULL, bsd->pbi_comm, sizeof(bsd->pbi_comm));
    return fnv1a(hash, title, sizeof(title));
}

int hw_processes(HWProcess **output) {
    if (!output) return -1;
    *output = NULL;
    mach_timebase_info_data_t timebase;
    if (mach_timebase_info(&timebase) != KERN_SUCCESS || timebase.denom == 0) return -1;
    pid_t *pids = NULL;
    int count = list_all_pids(&pids);
    if (count <= 0) return -1;
    HWProcess *items = calloc((size_t)count, sizeof(*items));
    if (!items) { free(pids); return -1; }
    HWGPUClientEntry *gpu_clients = NULL;
    int gpu_client_count = collect_gpu_clients(&gpu_clients);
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
        item->system_cpu_ns = (uint64_t)((__uint128_t)usage.ri_system_time * timebase.numer / timebase.denom);
        item->wakeups = add_u64_sat(usage.ri_pkg_idle_wkups, usage.ri_interrupt_wkups);
        item->pageins = usage.ri_pageins;
        item->memory_bytes = usage.ri_phys_footprint;
        item->disk_read_bytes = usage.ri_diskio_bytesread;
        item->disk_write_bytes = usage.ri_diskio_byteswritten;
        item->disk_bytes = add_u64_sat(usage.ri_diskio_bytesread, usage.ri_diskio_byteswritten);
        for (int g = 0; g < gpu_client_count; g++) {
            if (gpu_clients[g].pid == (int32_t)pid) {
                item->gpu_ns = gpu_clients[g].gpu_ns;
                item->has_gpu_client = 1;
                break;
            }
        }
        struct proc_bsdinfo bsd = {0};
        if (proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsd, (int)sizeof(bsd)) == (int)sizeof(bsd)) {
            item->ppid = (int32_t)bsd.pbi_ppid;
            item->bsd_birth = bsd_birth(&bsd);
            item->image_tag = image_tag(pid, &bsd);
            item->is_own_user = (bsd.pbi_uid == uid) ? 1 : 0;
            item->is_stopped = (bsd.pbi_status == SSTOP) ? 1 : 0;
        } else {
            item->ppid = -1;
        }
    }
    free(gpu_clients);
    free(pids);
    *output = items;
    return used;
}

int hw_user_process_tree(HWProcessNode **output) {
    if (!output) return -1;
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

int hw_set_background_verified(int32_t pid, uint64_t birth, int enabled) {
    if (!hw_process_alive(pid, birth)) return 0;
    errno = 0;
    if (setpriority(PRIO_DARWIN_PROCESS, (id_t)pid, enabled ? PRIO_DARWIN_BG : 0) == 0) return 1;
    return errno == ESRCH ? 0 : -1;
}

int hw_process_path(int32_t pid, char *buffer, uint32_t size) {
    if (!buffer || size == 0) return 0;
    int length = proc_pidpath(pid, buffer, size);
    if (length <= 0 || (uint32_t)length >= size) { buffer[0] = 0; return 0; }
    buffer[length] = 0;
    return length;
}

int hw_process_title(int32_t pid, char *buffer, uint32_t size) {
    if (!buffer || size == 0) return 0;
    buffer[0] = 0;
    struct proc_bsdinfo bsd = {0};
    if (proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsd, (int)sizeof(bsd)) != (int)sizeof(bsd)) return 0;
    return runtime_title(pid, &bsd, buffer, size);
}

static uint64_t monotonic_ms(void) {
    return clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) / 1000000ULL;
}

/* Requests only numeric counters and start dates via bounded posix_spawn, never command lines. */
int hw_read_ps_fallback(char **output) {
    if (!output) return -1;
    *output = NULL;

    int fds[2] = {-1, -1};
    if (pipe(fds) != 0) return -1;
    if (fcntl(fds[0], F_SETFD, FD_CLOEXEC) < 0 || fcntl(fds[1], F_SETFD, FD_CLOEXEC) < 0) {
        close(fds[0]);
        close(fds[1]);
        return -1;
    }

    posix_spawn_file_actions_t actions;
    if (posix_spawn_file_actions_init(&actions) != 0) {
        close(fds[0]);
        close(fds[1]);
        return -1;
    }
    int actions_rc = (fds[1] == STDOUT_FILENO)
        ? posix_spawn_file_actions_addinherit_np(&actions, fds[1])
        : posix_spawn_file_actions_adddup2(&actions, fds[1], STDOUT_FILENO);
    if (actions_rc == 0) {
        actions_rc = posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0);
    }
    if (actions_rc == 0) {
        actions_rc = posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0);
    }
    if (actions_rc != 0) {
        posix_spawn_file_actions_destroy(&actions);
        close(fds[0]);
        close(fds[1]);
        return -1;
    }

    posix_spawnattr_t attr;
    if (posix_spawnattr_init(&attr) != 0) {
        posix_spawn_file_actions_destroy(&actions);
        close(fds[0]);
        close(fds[1]);
        return -1;
    }
    if (posix_spawnattr_setflags(&attr, POSIX_SPAWN_CLOEXEC_DEFAULT) != 0) {
        posix_spawnattr_destroy(&attr);
        posix_spawn_file_actions_destroy(&actions);
        close(fds[0]);
        close(fds[1]);
        return -1;
    }

    char arg0[] = "/bin/ps";
    char arg1[] = "-axo";
    char arg2[] = "pid=,time=,lstart=";
    char *const argv[] = { arg0, arg1, arg2, NULL };
    char env0[] = "LC_ALL=C";
    char env1[] = "PATH=/usr/bin:/bin";
    char *const envp[] = { env0, env1, NULL };

    pid_t pid = -1;
    int spawn_rc = posix_spawn(&pid, "/bin/ps", &actions, &attr, argv, envp);
    posix_spawnattr_destroy(&attr);
    posix_spawn_file_actions_destroy(&actions);
    close(fds[1]);
    if (spawn_rc != 0 || pid <= 0) {
        close(fds[0]);
        return -1;
    }

    int fd_flags = fcntl(fds[0], F_GETFL, 0);
    if (fd_flags < 0 || fcntl(fds[0], F_SETFL, fd_flags | O_NONBLOCK) < 0) {
        close(fds[0]);
        kill(pid, SIGKILL);
        int st = 0;
        while (waitpid(pid, &st, 0) < 0 && errno == EINTR) {}
        return -1;
    }

    const size_t max_bytes = 1048576;
    size_t capacity = 32768;
    size_t used = 0;
    char *buf = malloc(capacity + 1);
    if (!buf) {
        close(fds[0]);
        kill(pid, SIGKILL);
        int st = 0;
        while (waitpid(pid, &st, 0) < 0 && errno == EINTR) {}
        return -1;
    }

    uint64_t deadline = monotonic_ms() + 2000ULL;
    int reached_eof = 0;
    int failed = 0;

    while (1) {
        if (used + 16384 > capacity && capacity < max_bytes) {
            size_t next_cap = capacity * 2;
            if (next_cap > max_bytes) next_cap = max_bytes;
            char *grown = realloc(buf, next_cap + 1);
            if (!grown) { failed = 1; break; }
            buf = grown;
            capacity = next_cap;
        }
        size_t space = capacity - used;
        ssize_t n = read(fds[0], buf + used, space);
        if (n > 0) {
            used += (size_t)n;
            if (used >= max_bytes) { failed = 1; break; }
            continue;
        }
        if (n == 0) {
            reached_eof = 1;
            break;
        }
        if (errno == EINTR) continue;
        if (errno == EAGAIN) {
            uint64_t now = monotonic_ms();
            if (now >= deadline) { failed = 1; break; }
            int timeout_ms = (int)(deadline - now);
            if (timeout_ms > 50) timeout_ms = 50;
            struct pollfd pfd = { .fd = fds[0], .events = POLLIN, .revents = 0 };
            int prc = poll(&pfd, 1, timeout_ms);
            if (prc < 0 && errno != EINTR) { failed = 1; break; }
            continue;
        }
        failed = 1;
        break;
    }
    close(fds[0]);

    int status = 0;
    pid_t waited = 0;
    int reaped = 0;
    if (reached_eof && !failed) {
        while (1) {
            waited = waitpid(pid, &status, WNOHANG);
            if (waited == pid) {
                reaped = 1;
                break;
            }
            if (waited < 0) {
                if (errno == EINTR) continue;
                if (errno == ECHILD) reaped = 1;
                failed = 1;
                break;
            }
            if (monotonic_ms() >= deadline) { failed = 1; break; }
            struct timespec ts = { .tv_sec = 0, .tv_nsec = 1000000L };
            nanosleep(&ts, NULL);
        }
    }

    if (failed || waited != pid) {
        if (!reaped) {
            kill(pid, SIGKILL);
            while (waitpid(pid, &status, 0) < 0 && errno == EINTR) {}
        }
        free(buf);
        return -1;
    }

    if (!WIFEXITED(status) || WEXITSTATUS(status) != 0) {
        free(buf);
        return -1;
    }

    buf[used] = '\0';
    *output = buf;
    return (int)used;
}

void hw_free_processes(HWProcess *items) { free(items); }
void hw_free_tree(HWProcessNode *nodes) { free(nodes); }
void hw_free_buffer(char *buffer) { free(buffer); }
