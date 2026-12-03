#include "DiskWalk.h"
#include <errno.h>
#include <libproc.h>
#include <mach/mach.h>
#include <signal.h>
#include <string.h>
#include <sys/sysctl.h>
#include <unistd.h>

int mc_process_stamp(int32_t pid, MCProcessStamp *stamp) {
    if (pid <= 1) return EPERM;
    int mib[] = {CTL_KERN, KERN_PROC, KERN_PROC_PID, pid};
    struct kinfo_proc info = {0};
    size_t size = sizeof(info);
    if (sysctl(mib, 4, &info, &size, NULL, 0) != 0) return errno;
    if (size != sizeof(info) || info.kp_proc.p_pid != pid || info.kp_proc.p_stat == SZOMB) return ESRCH;
    stamp->seconds = info.kp_proc.p_starttime.tv_sec;
    stamp->microseconds = info.kp_proc.p_starttime.tv_usec;
    stamp->uid = info.kp_eproc.e_ucred.cr_uid;
    return 0;
}

// Signal the kernel audit token, never a bare PID. A process that exits during
// the policy checks or password dialog cannot redirect the signal to its successor.
int mc_signal_instance(int32_t pid, MCProcessStamp expected, const char *path, int sig) {
    if (pid <= 1 || pid == getpid() || !path || path[0] != '/' ||
        strncmp(path, "/System/", 8) == 0 || (sig != SIGTERM && sig != SIGKILL)) return EPERM;
    mach_port_t name = MACH_PORT_NULL;
    if (task_name_for_pid(mach_task_self(), pid, &name) != KERN_SUCCESS) return EPERM;
    audit_token_t token;
    mach_msg_type_number_t n = TASK_AUDIT_TOKEN_COUNT;
    kern_return_t kr = task_info(name, TASK_AUDIT_TOKEN, (task_info_t)&token, &n);
    mach_port_deallocate(mach_task_self(), name);
    if (kr != KERN_SUCCESS || n != TASK_AUDIT_TOKEN_COUNT) return EPERM;

    MCProcessStamp actual;
    int error = mc_process_stamp(pid, &actual);
    if (error) return error;
    if (actual.seconds != expected.seconds || actual.microseconds != expected.microseconds ||
        actual.uid != expected.uid) return ESTALE;
    char current[PROC_PIDPATHINFO_MAXSIZE];
    if (proc_pidpath_audittoken(&token, current, sizeof(current)) <= 0) return errno ? errno : ESRCH;
    if (strcmp(current, path) != 0) return ESTALE;
    int result = proc_signal_with_audittoken(&token, sig);
    return result == -1 ? errno : result;
}
