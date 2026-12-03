#include "DiskWalk.h"
#include <fts.h>
#include <stdlib.h>
#include <sys/stat.h>
#include <errno.h>
#include <strings.h>
#include <string.h>

// FTS_PHYSICAL and FTS_XDEV keep this metadata-only walk on the same volume.
// A commutative fingerprint survives a change in directory enumeration order.
static uint64_t mix(uint64_t x) {
    x ^= x >> 30;
    x *= UINT64_C(0xbf58476d1ce4e5b9);
    x ^= x >> 27;
    x *= UINT64_C(0x94d049bb133111eb);
    return x ^ (x >> 31);
}

static void read_failure(MCMeasure *result, int code) {
    result->complete = false;
    if (!result->readError || code == EPERM) result->readError = code;
}

MCMeasure mc_measure(const char *path, MCCheck inspect, void *context) {
    MCMeasure result = {.complete = true, .allowed = true};
    char *roots[] = {(char *)path, NULL};
    FTS *tree = fts_open(roots, FTS_PHYSICAL | FTS_XDEV | FTS_NOCHDIR, NULL);
    if (!tree) { read_failure(&result, errno); return result; }
    dev_t device = 0;
    FTSENT *e;
    while ((errno = 0, e = fts_read(tree)) != NULL) {
        if (e->fts_info == FTS_DP) continue;
        if (e->fts_info == FTS_ERR || e->fts_info == FTS_NS || e->fts_info == FTS_DNR ||
            e->fts_info == FTS_DC) { read_failure(&result, e->fts_errno); continue; }
        const struct stat *s = e->fts_statp;
        if (e->fts_level == 0) device = s->st_dev;
        if (device != s->st_dev) { result.allowed = false; break; }
        if (e->fts_level && inspect) {
            int verdict = inspect(e->fts_name, e->fts_path, S_ISDIR(s->st_mode), context);
            if (verdict) {
                result.allowed = false;
                result.protectedItem = verdict > 0;
                break;
            }
        }
        if (S_ISREG(s->st_mode)) result.bytes += (uint64_t)s->st_blocks * 512;
        uint64_t name = 5381;
        for (const unsigned char *p = (const unsigned char *)e->fts_name; *p; ++p) name = name * 33 + *p;
        result.signature += mix(s->st_ino ^ mix(name) ^ mix(s->st_size) ^
                                mix(s->st_mtimespec.tv_sec) ^ mix(s->st_mtimespec.tv_nsec) ^
                                mix(s->st_ctimespec.tv_sec) ^ mix(s->st_ctimespec.tv_nsec));
    }
    if (!e && errno) read_failure(&result, errno);
    fts_close(tree);
    return result;
}

bool mc_walk(const char *root, int mode, int64_t limit, MCInspect visit, void *context) {
    char *roots[] = {(char *)root, NULL};
    FTS *tree = fts_open(roots, FTS_PHYSICAL | FTS_XDEV | FTS_NOCHDIR, NULL);
    if (!tree) return false;
    dev_t device = 0;
    bool complete = true;
    FTSENT *e;
    while ((errno = 0, e = fts_read(tree)) != NULL) {
        if (e->fts_info == FTS_DP) continue;
        if (e->fts_info == FTS_ERR || e->fts_info == FTS_NS || e->fts_info == FTS_DNR) {
            complete = false;
            continue;
        }
        if (!e->fts_level) { device = e->fts_statp->st_dev; continue; }
        if (e->fts_name[0] == '.' || e->fts_statp->st_dev != device) {
            if (e->fts_info == FTS_D) fts_set(tree, e, FTS_SKIP);
            continue;
        }
        if (e->fts_info == FTS_D) {
            if (!visit(e->fts_name, e->fts_path, true, context)) fts_set(tree, e, FTS_SKIP);
            continue;
        }
        if (e->fts_info != FTS_F) continue;
        const struct stat *s = e->fts_statp;
        const char *ext = strrchr(e->fts_name, '.');
        bool match = mode == 0 && s->st_size >= limit;
        if (mode == 1 && ext && s->st_atime < limit)
            match = !strcasecmp(ext, ".dmg") || !strcasecmp(ext, ".pkg") || !strcasecmp(ext, ".iso");
        if (mode == 2 && ext && s->st_mtime < limit)
            match = !strcasecmp(ext, ".log") || !strcasecmp(ext, ".ips") || strcasestr(e->fts_name, ".log.");
        if (match) visit(e->fts_name, e->fts_path, false, context);
    }
    if (errno) complete = false;
    fts_close(tree);
    return complete;
}

#include <sys/acl.h>

bool mc_no_write_acl(const char *path) {
    acl_t acl = acl_get_link_np(path, ACL_TYPE_EXTENDED);
    if (!acl) return errno == ENOENT;
    acl_entry_t entry;
    int status = acl_get_entry(acl, ACL_FIRST_ENTRY, &entry);
    bool safe = true;
    while (status == 0) {
        acl_tag_t tag;
        acl_permset_t perms;
        if (acl_get_tag_type(entry, &tag) || acl_get_permset(entry, &perms)) { safe = false; break; }
        if (tag == ACL_EXTENDED_ALLOW &&
            (acl_get_perm_np(perms, ACL_WRITE_DATA) || acl_get_perm_np(perms, ACL_APPEND_DATA)
             || acl_get_perm_np(perms, ACL_DELETE) || acl_get_perm_np(perms, ACL_DELETE_CHILD)
             || acl_get_perm_np(perms, ACL_WRITE_SECURITY) || acl_get_perm_np(perms, ACL_CHANGE_OWNER)
             || acl_get_perm_np(perms, ACL_WRITE_ATTRIBUTES) || acl_get_perm_np(perms, ACL_WRITE_EXTATTRIBUTES))) {
            safe = false; break;
        }
        status = acl_get_entry(acl, ACL_NEXT_ENTRY, &entry);
    }
    acl_free(acl);
    return safe;
}
