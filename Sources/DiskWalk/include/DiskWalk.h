#include <stdint.h>
#include <stdbool.h>

typedef struct {
    uint64_t bytes;
    uint64_t signature;
    bool complete;
    bool allowed;
    bool protectedItem;
    int readError;
} MCMeasure;

// Return false to protect an entire candidate. Symlinks are never followed.
typedef bool (*MCInspect)(const char *name, const char *path, bool directory, void *context);
// Positive means a policy match, negative means ownership could not be verified.
typedef int (*MCCheck)(const char *name, const char *path, bool directory, void *context);
MCMeasure mc_measure(const char *path, MCCheck inspect, void *context);
// Modes: 0 = files at least limit bytes, 1 = old installers, 2 = old logs.
// For the latter two limit is the cutoff Unix timestamp.
bool mc_walk(const char *root, int mode, int64_t limit, MCInspect visit, void *context);

#ifdef __OBJC__
#import "NativeTrash.h"
#endif

// A privileged launch configuration must not grant third parties ACL writes.
bool mc_no_write_acl(const char *path);

// Kernel process birth time distinguishes successive uses of the same PID.
typedef struct {
    int64_t seconds;
    int32_t microseconds;
    uint32_t uid;
} MCProcessStamp;
int mc_process_stamp(int32_t pid, MCProcessStamp *stamp);
int mc_signal_instance(int32_t pid, MCProcessStamp expected, const char *path, int signal);
