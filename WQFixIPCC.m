//
//  WQFixIPCC.m
//  WQ Files
//
//  Fix IPCC carrier bundle symlink & permission workflow.
//

#import "WQFixIPCC.h"
#import "WQAccess.h"
#import "WQAccessSafety.h"
#import "WQLocalization.h"
#import <dirent.h>
#import <errno.h>
#import <fcntl.h>
#import <limits.h>
#import <stdio.h>
#import <string.h>
#import <sys/stat.h>
#import <unistd.h>

#ifdef WQ_ACCESS_TESTING
static BOOL (^wq_fix_ipcc_test_hook)(NSString *stage);
#define WQ_IPCC_HOOK(stage) \
    do { if (wq_fix_ipcc_test_hook && !wq_fix_ipcc_test_hook(stage)) { errno = EIO; return NO; } } while (0)
#else
#define WQ_IPCC_HOOK(stage) ((void)0)
#endif

static NSString *wq_ipcc_errno(int err)
{
    return [NSString stringWithFormat:@"%s (errno %d)", strerror(err), err];
}

static BOOL wq_ipcc_is_denied(int err)
{
    return err == EPERM || err == EACCES;
}

NSString *WQIPCCCarrierCodeForInput(NSString *rawInput, WQIPCCCarrierStatus *status)
{
    NSString *trimmed = [(rawInput ?: @"") stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (trimmed.length == 0) {
        if (status) *status = WQIPCCCarrierEmpty;
        return nil;
    }
    NSDictionary<NSString *, NSString *> *carriers = @{
        @"vina": @"45202",
        @"mobi": @"45201",
        @"viettel": @"45204",
    };
    NSString *code = carriers[trimmed.lowercaseString];
    if (code) {
        if (status) *status = WQIPCCCarrierValid;
        return code;
    }
    if (status) *status = WQIPCCCarrierInvalid;
    return nil;
}

@implementation WQFixIPCCConfig

+ (instancetype)defaultConfig
{
    WQFixIPCCConfig *cfg = [WQFixIPCCConfig new];
    cfg.carrierBundleRoot = @"/var/mobile/Library/Carrier Bundles";
    cfg.defaultBundleSymlinkTarget = @"/var/mobile/Library/Carrier Bundles/Carrier/Default.bundle";
    cfg.systemCarrierBundlesRoot = @"/System/Library/Carrier Bundles/iPhone";
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject
        ?: [NSHomeDirectory() stringByAppendingPathComponent:@"Documents"];
    cfg.backupRoot = [docs stringByAppendingPathComponent:@"FixIPCCBackups"];
    return cfg;
}

@end

@implementation WQFixIPCCResult
- (instancetype)init
{
    if ((self = [super init])) {
        _verifiedSymlinks = @{};
        _summaryText = @"";
    }
    return self;
}
@end

#pragma mark - Low-level safe filesystem helpers

static BOOL wq_ipcc_lstat(NSString *rawPath, struct stat *st, int *outErrno)
{
    NSString *path = WQCanonicalVarPath(rawPath);
    if (lstat(path.fileSystemRepresentation, st) == 0) return YES;
    if (wq_ipcc_is_denied(errno)) {
        wq_grant(path.stringByDeletingLastPathComponent);
        if (lstat(path.fileSystemRepresentation, st) == 0) return YES;
        wq_grant(path);
        if (lstat(path.fileSystemRepresentation, st) == 0) return YES;
    }
    if (outErrno) *outErrno = errno;
    return NO;
}

static BOOL wq_ipcc_stat_followed(NSString *rawPath, struct stat *st, int *outErrno)
{
    NSString *path = WQCanonicalVarPath(rawPath);
    if (stat(path.fileSystemRepresentation, st) == 0) return YES;
    if (wq_ipcc_is_denied(errno)) {
        wq_grant(path.stringByDeletingLastPathComponent);
        if (stat(path.fileSystemRepresentation, st) == 0) return YES;
        wq_grant(path);
        if (stat(path.fileSystemRepresentation, st) == 0) return YES;
    }
    if (outErrno) *outErrno = errno;
    return NO;
}

static int wq_ipcc_open_dir(NSString *rawPath, int flags, int *outErrno)
{
    NSString *path = WQCanonicalVarPath(rawPath);
    int fd = WQOpenDirectoryNoLinksFlags(path, flags);
    if (fd < 0 && wq_ipcc_is_denied(errno)) {
        wq_grant(path);
        fd = WQOpenDirectoryNoLinksFlags(path, flags);
    }
    if (fd < 0 && outErrno) *outErrno = errno;
    return fd;
}

static BOOL wq_ipcc_readlink(NSString *rawPath, NSString **targetOut, int *outErrno)
{
    NSString *path = WQCanonicalVarPath(rawPath);
    NSString *parentPath = path.stringByDeletingLastPathComponent;
    int err = 0;
    int parent = wq_ipcc_open_dir(parentPath, O_SEARCH, &err);
    if (parent < 0) {
        if (outErrno) *outErrno = err;
        return NO;
    }
    const char *name = path.lastPathComponent.fileSystemRepresentation;
    char buf[PATH_MAX + 1];
    ssize_t n = readlinkat(parent, name, buf, sizeof(buf) - 1);
    if (n < 0 && wq_ipcc_is_denied(errno)) {
        wq_grant(parentPath);
        n = readlinkat(parent, name, buf, sizeof(buf) - 1);
    }
    err = errno;
    close(parent);
    if (n < 0) {
        if (outErrno) *outErrno = err;
        return NO;
    }
    buf[n] = '\0';
    NSString *target = [NSFileManager.defaultManager stringWithFileSystemRepresentation:buf length:(NSUInteger)n];
    if (!target) {
        if (outErrno) *outErrno = EILSEQ;
        return NO;
    }
    if (targetOut) *targetOut = target;
    return YES;
}

static BOOL wq_ipcc_chmod_dir(NSString *rawPath, mode_t wantedMode, NSString **errorText)
{
    NSString *path = WQCanonicalVarPath(rawPath);
    int err = 0;
    int fd = wq_ipcc_open_dir(path, O_RDONLY, &err);
    if (fd < 0) {
        if (errorText) *errorText = [NSString stringWithFormat:@"%@: %@", path, wq_ipcc_errno(err)];
        return NO;
    }
    struct stat before;
    if (fstat(fd, &before) != 0 || !S_ISDIR(before.st_mode)) {
        err = errno;
        close(fd);
        if (errorText) *errorText = [NSString stringWithFormat:@"%@: %@", path, wq_ipcc_errno(err)];
        return NO;
    }
    mode_t fullWanted = (before.st_mode & 07000) | (wantedMode & 0777);
    int rc = fchmod(fd, fullWanted);
    if (rc != 0 && wq_ipcc_is_denied(errno)) {
        wq_grant(path.stringByDeletingLastPathComponent);
        wq_grant(path);
        rc = fchmod(fd, fullWanted);
    }
    err = errno;
    struct stat after;
    BOOL verified = (rc == 0) && (fstat(fd, &after) == 0) && ((after.st_mode & 07777) == fullWanted);
    if (rc == 0 && !verified) err = EAGAIN;
    close(fd);
    if (!verified) {
        if (errorText) *errorText = [NSString stringWithFormat:@"chmod %@ -> %03o: %@", path, (unsigned)(wantedMode & 0777), wq_ipcc_errno(err)];
        return NO;
    }
    return YES;
}

static BOOL wq_ipcc_mkdir(NSString *rawPath, mode_t mode, NSString **errorText)
{
    NSString *path = WQCanonicalVarPath(rawPath);
    NSString *parentPath = path.stringByDeletingLastPathComponent;
    int err = 0;
    int parent = wq_ipcc_open_dir(parentPath, O_SEARCH, &err);
    if (parent < 0) {
        if (errorText) *errorText = [NSString stringWithFormat:@"%@: %@", parentPath, wq_ipcc_errno(err)];
        return NO;
    }
    const char *name = path.lastPathComponent.fileSystemRepresentation;
    int rc = mkdirat(parent, name, mode);
    if (rc != 0 && wq_ipcc_is_denied(errno)) {
        wq_grant(parentPath);
        rc = mkdirat(parent, name, mode);
    }
    err = errno;
    if (rc == 0) (void)WQSyncDirectory(parent);
    close(parent);
    if (rc != 0) {
        if (errorText) *errorText = [NSString stringWithFormat:@"mkdir %@: %@", path, wq_ipcc_errno(err)];
        return NO;
    }
    return YES;
}

static BOOL wq_ipcc_rmdir_if_empty(NSString *rawPath, NSString **errorText)
{
    NSString *path = WQCanonicalVarPath(rawPath);
    NSString *parentPath = path.stringByDeletingLastPathComponent;
    int err = 0;
    int parent = wq_ipcc_open_dir(parentPath, O_SEARCH, &err);
    if (parent < 0) {
        if (errorText) *errorText = [NSString stringWithFormat:@"%@: %@", parentPath, wq_ipcc_errno(err)];
        return NO;
    }
    const char *name = path.lastPathComponent.fileSystemRepresentation;
    struct stat st;
    if (fstatat(parent, name, &st, AT_SYMLINK_NOFOLLOW) != 0) {
        err = errno;
        close(parent);
        if (err == ENOENT) return YES;
        if (errorText) *errorText = [NSString stringWithFormat:@"rmdir %@: %@", path, wq_ipcc_errno(err)];
        return NO;
    }
    if (!S_ISDIR(st.st_mode)) {
        close(parent);
        if (errorText) *errorText = [NSString stringWithFormat:@"rmdir %@: not a directory", path];
        return NO;
    }
    int rc = unlinkat(parent, name, AT_REMOVEDIR);
    if (rc != 0 && wq_ipcc_is_denied(errno)) {
        wq_grant(parentPath);
        rc = unlinkat(parent, name, AT_REMOVEDIR);
    }
    err = errno;
    if (rc == 0) (void)WQSyncDirectory(parent);
    close(parent);
    if (rc != 0) {
        if (errorText) *errorText = [NSString stringWithFormat:@"rmdir %@: %@", path, wq_ipcc_errno(err)];
        return NO;
    }
    return YES;
}

static BOOL wq_ipcc_move_item(NSString *rawSrc, NSString *rawDst, NSString **errorText)
{
    NSString *src = WQCanonicalVarPath(rawSrc);
    NSString *dst = WQCanonicalVarPath(rawDst);
    NSString *srcParent = src.stringByDeletingLastPathComponent;
    NSString *dstParent = dst.stringByDeletingLastPathComponent;
    int err = 0;
    int fromFd = wq_ipcc_open_dir(srcParent, O_SEARCH, &err);
    if (fromFd < 0) {
        if (errorText) *errorText = [NSString stringWithFormat:@"%@: %@", srcParent, wq_ipcc_errno(err)];
        return NO;
    }
    int toFd = wq_ipcc_open_dir(dstParent, O_SEARCH, &err);
    if (toFd < 0) {
        close(fromFd);
        if (errorText) *errorText = [NSString stringWithFormat:@"%@: %@", dstParent, wq_ipcc_errno(err)];
        return NO;
    }
    const char *srcName = src.lastPathComponent.fileSystemRepresentation;
    const char *dstName = dst.lastPathComponent.fileSystemRepresentation;
    int rc = renameatx_np(fromFd, srcName, toFd, dstName, RENAME_EXCL);
    if (rc != 0 && wq_ipcc_is_denied(errno)) {
        wq_grant(srcParent);
        wq_grant(dstParent);
        wq_grant(src);
        rc = renameatx_np(fromFd, srcName, toFd, dstName, RENAME_EXCL);
    }
    err = errno;
    if (rc == 0) {
        (void)WQSyncDirectory(toFd);
        (void)WQSyncDirectory(fromFd);
    }
    close(fromFd);
    close(toFd);
    if (rc != 0) {
        if (errorText) *errorText = [NSString stringWithFormat:@"move %@ -> %@: %@", src, dst, wq_ipcc_errno(err)];
        return NO;
    }
    return YES;
}

// Safely removes an existing symlink (never a real file/folder) and creates a
// new symlink pointing to `target`.
static BOOL wq_ipcc_replace_symlink(NSString *rawLinkPath, NSString *target, BOOL *unlinkedOld, NSString **errorText)
{
    if (unlinkedOld) *unlinkedOld = NO;
    NSString *linkPath = WQCanonicalVarPath(rawLinkPath);
    NSString *parentPath = linkPath.stringByDeletingLastPathComponent;
    int err = 0;
    int parent = wq_ipcc_open_dir(parentPath, O_SEARCH, &err);
    if (parent < 0) {
        if (errorText) *errorText = [NSString stringWithFormat:@"%@: %@", parentPath, wq_ipcc_errno(err)];
        return NO;
    }
    const char *name = linkPath.lastPathComponent.fileSystemRepresentation;
    struct stat st;
    if (fstatat(parent, name, &st, AT_SYMLINK_NOFOLLOW) == 0) {
        if (!S_ISLNK(st.st_mode)) {
            close(parent);
            if (errorText) *errorText = [NSString stringWithFormat:@"Refusing to remove non-symlink item at %@", linkPath];
            return NO;
        }
        int urc = unlinkat(parent, name, 0);
        if (urc != 0 && wq_ipcc_is_denied(errno)) {
            wq_grant(parentPath);
            urc = unlinkat(parent, name, 0);
        }
        if (urc != 0) {
            err = errno;
            close(parent);
            if (errorText) *errorText = [NSString stringWithFormat:@"unlink %@: %@", linkPath, wq_ipcc_errno(err)];
            return NO;
        }
        if (unlinkedOld) *unlinkedOld = YES;
    } else if (errno != ENOENT) {
        err = errno;
        close(parent);
        if (errorText) *errorText = [NSString stringWithFormat:@"stat %@: %@", linkPath, wq_ipcc_errno(err)];
        return NO;
    }

    int src = symlinkat(target.fileSystemRepresentation, parent, name);
    if (src != 0 && wq_ipcc_is_denied(errno)) {
        wq_grant(parentPath);
        src = symlinkat(target.fileSystemRepresentation, parent, name);
    }
    err = errno;
    if (src == 0) (void)WQSyncDirectory(parent);
    close(parent);
    if (src != 0) {
        if (errorText) *errorText = [NSString stringWithFormat:@"symlink %@ -> %@: %@", linkPath, target, wq_ipcc_errno(err)];
        return NO;
    }
    return YES;
}

static BOOL wq_ipcc_unlink_symlink_only(NSString *rawLinkPath, NSString **errorText)
{
    NSString *linkPath = WQCanonicalVarPath(rawLinkPath);
    NSString *parentPath = linkPath.stringByDeletingLastPathComponent;
    int err = 0;
    int parent = wq_ipcc_open_dir(parentPath, O_SEARCH, &err);
    if (parent < 0) {
        if (errorText) *errorText = [NSString stringWithFormat:@"%@: %@", parentPath, wq_ipcc_errno(err)];
        return NO;
    }
    const char *name = linkPath.lastPathComponent.fileSystemRepresentation;
    struct stat st;
    if (fstatat(parent, name, &st, AT_SYMLINK_NOFOLLOW) != 0) {
        err = errno;
        close(parent);
        if (err == ENOENT) return YES;
        if (errorText) *errorText = [NSString stringWithFormat:@"stat %@: %@", linkPath, wq_ipcc_errno(err)];
        return NO;
    }
    if (!S_ISLNK(st.st_mode)) {
        close(parent);
        if (errorText) *errorText = [NSString stringWithFormat:@"Refusing to delete non-symlink %@", linkPath];
        return NO;
    }
    int rc = unlinkat(parent, name, 0);
    if (rc != 0 && wq_ipcc_is_denied(errno)) {
        wq_grant(parentPath);
        rc = unlinkat(parent, name, 0);
    }
    err = errno;
    if (rc == 0) (void)WQSyncDirectory(parent);
    close(parent);
    if (rc != 0) {
        if (errorText) *errorText = [NSString stringWithFormat:@"unlink %@: %@", linkPath, wq_ipcc_errno(err)];
        return NO;
    }
    return YES;
}

static NSString *wq_ipcc_find_overlay_plist(NSString *overlayDir, NSString *mccMnc, NSString **errorText)
{
    NSString *canonicalOverlay = WQCanonicalVarPath(overlayDir);
    int err = 0;
    int dirFd = wq_ipcc_open_dir(canonicalOverlay, O_RDONLY, &err);
    if (dirFd < 0) {
        if (errorText) *errorText = [NSString stringWithFormat:@"Overlay directory %@: %@", canonicalOverlay, wq_ipcc_errno(err)];
        return nil;
    }
    DIR *dir = fdopendir(dirFd);
    if (!dir) {
        err = errno;
        close(dirFd);
        if (errorText) *errorText = [NSString stringWithFormat:@"Overlay directory %@: %@", canonicalOverlay, wq_ipcc_errno(err)];
        return nil;
    }
    NSMutableArray<NSString *> *candidates = [NSMutableArray new];
    struct dirent *entry;
    while ((entry = readdir(dir)) != NULL) {
        if (strcmp(entry->d_name, ".") == 0 || strcmp(entry->d_name, "..") == 0) continue;
        NSString *name = [NSFileManager.defaultManager stringWithFileSystemRepresentation:entry->d_name length:strlen(entry->d_name)];
        if (!name.length) continue;
        if (![name.pathExtension.lowercaseString isEqualToString:@"plist"]) continue;
        if (![name containsString:mccMnc]) continue;
        [candidates addObject:name];
    }
    closedir(dir);

    [candidates sortUsingSelector:@selector(compare:)];
    for (NSString *name in candidates) {
        // Use the caller's original path spelling for the symlink target.
        // canonicalOverlay is only for filesystem access; on iOS /var may
        // resolve to /private/var, but the symlink should retain /var.
        NSString *fullPath = [canonicalOverlay stringByAppendingPathComponent:name];
        struct stat st;
        if (wq_ipcc_stat_followed(fullPath, &st, NULL) && S_ISREG(st.st_mode)) {
            return [overlayDir stringByAppendingPathComponent:name];
        }
    }
    if (errorText) {
        *errorText = [NSString stringWithFormat:@"No Overlay .plist file matching %@ found in %@", mccMnc, canonicalOverlay];
    }
    return nil;
}

#pragma mark - Backup & Rollback

@interface WQFixIPCCPlannedLink : NSObject
@property (nonatomic, copy) NSString *path;
@property (nonatomic, copy) NSString *targetPath;
@property (nonatomic, assign) BOOL existed;
@property (nonatomic, copy) NSString *oldTarget;
@property (nonatomic, assign) BOOL applied;
@property (nonatomic, copy) NSString *stageTag;
@end

@implementation WQFixIPCCPlannedLink
@end

static BOOL wq_ipcc_apply_rollback(NSString *bundleLinksDir,
                                   mode_t bundleLinksOrigMode,
                                   BOOL bundleLinksModeChanged,
                                   NSString *preferencesDir,
                                   mode_t preferencesOrigMode,
                                   BOOL preferencesModeChanged,
                                   NSString *carrierDir,
                                   BOOL createdCarrierDir,
                                   NSString *defaultSrc,
                                   NSString *defaultDst,
                                   BOOL movedDefault,
                                   NSArray<WQFixIPCCPlannedLink *> *appliedLinks,
                                   NSString **rollbackErrorOut)
{
    NSMutableArray<NSString *> *errors = [NSMutableArray new];
    NSString *err = nil;

    // Ensure write permissions are temporarily present before restoring links.
    struct stat blSt;
    if (wq_ipcc_lstat(bundleLinksDir, &blSt, NULL) && (blSt.st_mode & S_IWUSR) == 0) {
        if (!wq_ipcc_chmod_dir(bundleLinksDir, (blSt.st_mode & 07777) | S_IWUSR, &err)) {
            if (err) [errors addObject:err];
        } else {
            bundleLinksModeChanged = YES;
        }
    }
    struct stat prefSt;
    if (wq_ipcc_lstat(preferencesDir, &prefSt, NULL) && (prefSt.st_mode & S_IWUSR) == 0) {
        if (!wq_ipcc_chmod_dir(preferencesDir, (prefSt.st_mode & 07777) | S_IWUSR, &err)) {
            if (err) [errors addObject:err];
        } else {
            preferencesModeChanged = YES;
        }
    }

    // Undo symlinks in reverse order.
    for (WQFixIPCCPlannedLink *link in [appliedLinks reverseObjectEnumerator]) {
        err = nil;
        if (!wq_ipcc_unlink_symlink_only(link.path, &err)) {
            if (err) [errors addObject:err];
            continue;
        }
        if (link.existed && link.oldTarget) {
            err = nil;
            if (!wq_ipcc_replace_symlink(link.path, link.oldTarget, NULL, &err)) {
                if (err) [errors addObject:err];
            }
        }
    }

    if (movedDefault) {
        err = nil;
        if (!wq_ipcc_move_item(defaultDst, defaultSrc, &err)) {
            if (err) [errors addObject:err];
        }
    }

    if (createdCarrierDir) {
        err = nil;
        if (!wq_ipcc_rmdir_if_empty(carrierDir, &err)) {
            if (err) [errors addObject:err];
        }
    }

    if (preferencesModeChanged) {
        err = nil;
        if (!wq_ipcc_chmod_dir(preferencesDir, preferencesOrigMode, &err)) {
            if (err) [errors addObject:err];
        }
    }
    if (bundleLinksModeChanged) {
        err = nil;
        if (!wq_ipcc_chmod_dir(bundleLinksDir, bundleLinksOrigMode, &err)) {
            if (err) [errors addObject:err];
        }
    }

    if (errors.count > 0) {
        if (rollbackErrorOut) *rollbackErrorOut = [errors componentsJoinedByString:@"\n"];
        return NO;
    }
    return YES;
}

static BOOL wq_ipcc_write_backup(NSString *backupRoot,
                                 NSString *sim1Code,
                                 NSString *sim2Code,
                                 NSString *bundleLinksDir,
                                 mode_t bundleLinksMode,
                                 NSString *preferencesDir,
                                 mode_t preferencesMode,
                                 NSString *carrierDir,
                                 BOOL carrierDirExisted,
                                 NSString *defaultSrc,
                                 NSString *defaultDst,
                                 BOOL willMoveDefault,
                                 NSArray<WQFixIPCCPlannedLink *> *plannedLinks,
                                 NSString **outBackupPath,
                                 NSString **errorText)
{
    NSFileManager *fm = NSFileManager.defaultManager;
    NSError *nsErr = nil;
    if (![fm createDirectoryAtPath:backupRoot withIntermediateDirectories:YES attributes:nil error:&nsErr]) {
        if (errorText) *errorText = nsErr.localizedDescription ?: @"Cannot create backup directory";
        return NO;
    }
    NSMutableArray<NSDictionary *> *linksInfo = [NSMutableArray arrayWithCapacity:plannedLinks.count];
    for (WQFixIPCCPlannedLink *link in plannedLinks) {
        [linksInfo addObject:@{
            @"path": link.path,
            @"existed": @(link.existed),
            @"oldTarget": link.oldTarget ?: @"",
            @"newTarget": link.targetPath,
        }];
    }
    NSDictionary *snapshot = @{
        @"version": @1,
        @"timestamp": @(NSDate.date.timeIntervalSince1970),
        @"sim1Code": sim1Code ?: @"",
        @"sim2Code": sim2Code ?: @"",
        @"bundleLinksDir": bundleLinksDir,
        @"bundleLinksMode": @(bundleLinksMode),
        @"preferencesDir": preferencesDir,
        @"preferencesMode": @(preferencesMode),
        @"carrierDir": carrierDir,
        @"carrierDirExisted": @(carrierDirExisted),
        @"defaultSrc": defaultSrc,
        @"defaultDst": defaultDst,
        @"movedDefault": @(willMoveDefault),
        @"symlinks": linksInfo,
    };
    NSData *plistData = [NSPropertyListSerialization dataWithPropertyList:snapshot
                                                                   format:NSPropertyListXMLFormat_v1_0
                                                                  options:0
                                                                    error:&nsErr];
    if (!plistData) {
        if (errorText) *errorText = nsErr.localizedDescription ?: @"Cannot encode backup";
        return NO;
    }
    NSDateFormatter *fmt = [NSDateFormatter new];
    fmt.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    fmt.dateFormat = @"yyyyMMdd-HHmmss";
    NSString *name = [NSString stringWithFormat:@"fix-ipcc-%@-%@.plist",
                      [fmt stringFromDate:NSDate.date],
                      [NSUUID.UUID.UUIDString substringToIndex:8]];
    NSString *backupPath = [backupRoot stringByAppendingPathComponent:name];
    if (![plistData writeToFile:backupPath options:NSDataWritingAtomic error:&nsErr]) {
        if (errorText) *errorText = nsErr.localizedDescription ?: @"Cannot write backup file";
        return NO;
    }
    if (outBackupPath) *outBackupPath = backupPath;
    return YES;
}

BOOL WQFixIPCCRestoreBackup(NSString *backupPath, WQFixIPCCConfig *config, NSString **errorText)
{
    (void)config;
    NSData *data = [NSData dataWithContentsOfFile:backupPath];
    if (!data) {
        if (errorText) *errorText = [NSString stringWithFormat:@"Cannot read backup file: %@", backupPath];
        return NO;
    }
    NSError *nsErr = nil;
    NSDictionary *snapshot = [NSPropertyListSerialization propertyListWithData:data options:NSPropertyListImmutable format:NULL error:&nsErr];
    if (![snapshot isKindOfClass:NSDictionary.class]) {
        if (errorText) *errorText = nsErr.localizedDescription ?: @"Invalid backup plist";
        return NO;
    }
    NSString *bundleLinksDir = snapshot[@"bundleLinksDir"];
    NSString *preferencesDir = snapshot[@"preferencesDir"];
    NSString *carrierDir = snapshot[@"carrierDir"];
    NSString *defaultSrc = snapshot[@"defaultSrc"];
    NSString *defaultDst = snapshot[@"defaultDst"];
    NSArray *symlinks = snapshot[@"symlinks"];
    if (![bundleLinksDir isKindOfClass:NSString.class] ||
        ![preferencesDir isKindOfClass:NSString.class] ||
        ![carrierDir isKindOfClass:NSString.class] ||
        ![defaultSrc isKindOfClass:NSString.class] ||
        ![defaultDst isKindOfClass:NSString.class] ||
        ![symlinks isKindOfClass:NSArray.class]) {
        if (errorText) *errorText = @"Incomplete backup metadata";
        return NO;
    }
    mode_t blMode = (mode_t)[snapshot[@"bundleLinksMode"] unsignedShortValue];
    mode_t prefMode = (mode_t)[snapshot[@"preferencesMode"] unsignedShortValue];
    BOOL carrierExisted = [snapshot[@"carrierDirExisted"] boolValue];
    BOOL movedDefault = [snapshot[@"movedDefault"] boolValue];

    NSMutableArray<WQFixIPCCPlannedLink *> *links = [NSMutableArray arrayWithCapacity:symlinks.count];
    for (id item in symlinks) {
        if (![item isKindOfClass:NSDictionary.class]) continue;
        NSString *p = item[@"path"];
        if (![p isKindOfClass:NSString.class] || !p.length) continue;
        WQFixIPCCPlannedLink *link = [WQFixIPCCPlannedLink new];
        link.path = p;
        link.existed = [item[@"existed"] boolValue];
        NSString *oldTarget = item[@"oldTarget"];
        link.oldTarget = ([oldTarget isKindOfClass:NSString.class] && oldTarget.length) ? oldTarget : nil;
        link.applied = YES;
        [links addObject:link];
    }

    struct stat st;
    BOOL hasMovedDefault = movedDefault && wq_ipcc_lstat(defaultDst, &st, NULL) && !wq_ipcc_lstat(defaultSrc, &st, NULL);
    BOOL shouldRemoveCarrier = !carrierExisted && wq_ipcc_lstat(carrierDir, &st, NULL);

    return wq_ipcc_apply_rollback(bundleLinksDir, blMode, YES,
                                  preferencesDir, prefMode, YES,
                                  carrierDir, shouldRemoveCarrier,
                                  defaultSrc, defaultDst, hasMovedDefault,
                                  links, errorText);
}

#pragma mark - Execution

static BOOL wq_ipcc_verify_symlink(NSString *linkPath, NSString *expectedTarget, NSString **errorText)
{
    struct stat st;
    int err = 0;
    if (!wq_ipcc_lstat(linkPath, &st, &err)) {
        if (errorText) *errorText = [NSString stringWithFormat:@"Missing symlink %@: %@", linkPath, wq_ipcc_errno(err)];
        return NO;
    }
    if (!S_ISLNK(st.st_mode)) {
        if (errorText) *errorText = [NSString stringWithFormat:@"Expected symlink at %@, found non-symlink", linkPath];
        return NO;
    }
    NSString *actualTarget = nil;
    if (!wq_ipcc_readlink(linkPath, &actualTarget, &err)) {
        if (errorText) *errorText = [NSString stringWithFormat:@"Cannot read symlink %@: %@", linkPath, wq_ipcc_errno(err)];
        return NO;
    }
    if (![actualTarget isEqualToString:expectedTarget]) {
        if (errorText) *errorText = [NSString stringWithFormat:@"Symlink %@ points to %@, expected %@", linkPath, actualTarget, expectedTarget];
        return NO;
    }
    // System paths may be protected or unavailable to this process.
    // Keep validating the symlink itself and its exact target string, but
    // skip the target-resolution check for targets inside /System.
    BOOL targetIsSystemPath =
        [expectedTarget isEqualToString:@"/System"] ||
        [expectedTarget hasPrefix:@"/System/"];

    if (!targetIsSystemPath) {
        struct stat targetSt;
        if (!wq_ipcc_stat_followed(linkPath, &targetSt, &err)) {
            if (errorText) *errorText = [NSString stringWithFormat:@"Symlink target does not resolve for %@ -> %@: %@", linkPath, expectedTarget, wq_ipcc_errno(err)];
            return NO;
        }
    }
    return YES;
}

WQFixIPCCResult *WQFixIPCCExecute(NSString *sim1Input, NSString *sim2Input, WQFixIPCCConfig *config)
{
    WQFixIPCCResult *result = [WQFixIPCCResult new];
    WQFixIPCCConfig *cfg = config ?: [WQFixIPCCConfig defaultConfig];

    // 1. Validate & resolve carrier inputs.
    WQIPCCCarrierStatus sim1Status = WQIPCCCarrierEmpty;
    WQIPCCCarrierStatus sim2Status = WQIPCCCarrierEmpty;
    NSString *sim1Code = WQIPCCCarrierCodeForInput(sim1Input, &sim1Status);
    NSString *sim2Code = WQIPCCCarrierCodeForInput(sim2Input, &sim2Status);

    if (sim1Status == WQIPCCCarrierInvalid) {
        NSString *trimmed = [(sim1Input ?: @"") stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        result.errorText = WQLocalizedFormat(@"Invalid carrier for SIM 1: \"%@\". Valid values: vina, mobi, viettel.", trimmed);
        result.summaryText = result.errorText;
        return result;
    }
    if (sim2Status == WQIPCCCarrierInvalid) {
        NSString *trimmed = [(sim2Input ?: @"") stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        result.errorText = WQLocalizedFormat(@"Invalid carrier for SIM 2: \"%@\". Valid values: vina, mobi, viettel.", trimmed);
        result.summaryText = result.errorText;
        return result;
    }
    if (sim1Status == WQIPCCCarrierEmpty && sim2Status == WQIPCCCarrierEmpty) {
        result.noOp = YES;
        result.errorText = WQLocalized(@"Both SIM 1 and SIM 2 are empty. Nothing was changed.");
        result.summaryText = result.errorText;
        return result;
    }
    result.sim1Code = sim1Code;
    result.sim2Code = sim2Code;

    // 2. Canonicalize base paths and check directory structure.
    NSString *rootDir = WQCanonicalVarPath(cfg.carrierBundleRoot);
    NSString *bundleLinksDir = [rootDir stringByAppendingPathComponent:@"BundleLinks"];
    NSString *preferencesDir = [rootDir stringByAppendingPathComponent:@"Library/Preferences"];
    // Keep the logical /var path for symlink destinations. Filesystem helper
    // functions canonicalize it internally when accessing the directory.
    NSString *overlayDir = [[cfg.carrierBundleRoot stringByStandardizingPath]
        stringByAppendingPathComponent:@"Overlay"];
    NSString *carrierDir = [rootDir stringByAppendingPathComponent:@"Carrier"];
    NSString *defaultSrc = [rootDir stringByAppendingPathComponent:@"Default.bundle"];
    NSString *defaultDst = [carrierDir stringByAppendingPathComponent:@"Default.bundle"];

    for (NSString *dir in @[rootDir, bundleLinksDir, preferencesDir, overlayDir]) {
        struct stat st;
        int err = 0;
        if (!wq_ipcc_lstat(dir, &st, &err)) {
            result.errorText = [NSString stringWithFormat:@"%@: %@", dir, wq_ipcc_errno(err)];
            result.summaryText = result.errorText;
            return result;
        }
        if (!S_ISDIR(st.st_mode)) {
            result.errorText = [NSString stringWithFormat:@"Expected directory at %@", dir];
            result.summaryText = result.errorText;
            return result;
        }
    }

    // Check B1 readiness before touching anything.
    struct stat carrierDirSt;
    int carrierDirErr = 0;
    BOOL carrierDirExisted = wq_ipcc_lstat(carrierDir, &carrierDirSt, &carrierDirErr);
    if (carrierDirExisted) {
        if (!S_ISDIR(carrierDirSt.st_mode)) {
            result.errorText = [NSString stringWithFormat:@"%@ exists and is not a directory", carrierDir];
            result.summaryText = result.errorText;
            return result;
        }
    } else if (carrierDirErr != ENOENT) {
        result.errorText = [NSString stringWithFormat:@"%@: %@", carrierDir, wq_ipcc_errno(carrierDirErr)];
        result.summaryText = result.errorText;
        return result;
    }

    struct stat defaultDstSt;
    int defaultDstErr = 0;
    BOOL defaultAlreadyMoved = wq_ipcc_lstat(defaultDst, &defaultDstSt, &defaultDstErr);
    if (!defaultAlreadyMoved && defaultDstErr != ENOENT) {
        result.errorText = [NSString stringWithFormat:@"%@: %@", defaultDst, wq_ipcc_errno(defaultDstErr)];
        result.summaryText = result.errorText;
        return result;
    }
    if (defaultAlreadyMoved) {
        struct stat followed;
        int ferr = 0;
        if (!wq_ipcc_stat_followed(defaultDst, &followed, &ferr)) {
            result.errorText = [NSString stringWithFormat:@"%@: %@", defaultDst, wq_ipcc_errno(ferr)];
            result.summaryText = result.errorText;
            return result;
        }
    } else {
        struct stat defaultSrcSt;
        int serr = 0;
        if (!wq_ipcc_lstat(defaultSrc, &defaultSrcSt, &serr)) {
            result.errorText = [NSString stringWithFormat:@"Missing Default.bundle at %@: %@", defaultSrc, wq_ipcc_errno(serr)];
            result.summaryText = result.errorText;
            return result;
        }
    }

    // Check SIM 1 and SIM 2 targets exist BEFORE any mutation.
    NSString *sim1BundleTarget = nil;
    NSString *sim1OverlayTarget = nil;
    if (sim1Code) {
        sim1BundleTarget = [cfg.systemCarrierBundlesRoot stringByAppendingPathComponent:sim1Code];
       
        NSString *overlayErr = nil;
        sim1OverlayTarget = wq_ipcc_find_overlay_plist(overlayDir, sim1Code, &overlayErr);
        if (!sim1OverlayTarget) {
            result.errorText = overlayErr;
            result.summaryText = result.errorText;
            return result;
        }
    }

    NSString *sim2BundleTarget = nil;
    NSString *sim2OverlayTarget = nil;
    if (sim2Code) {
        sim2BundleTarget = [cfg.systemCarrierBundlesRoot stringByAppendingPathComponent:sim2Code];
        
        
        NSString *overlayErr = nil;
        sim2OverlayTarget = wq_ipcc_find_overlay_plist(overlayDir, sim2Code, &overlayErr);
        if (!sim2OverlayTarget) {
            result.errorText = overlayErr;
            result.summaryText = result.errorText;
            return result;
        }
    }

    // Build planned symlink updates & verify NONE of the destinations is a real file/folder.
    NSMutableArray<WQFixIPCCPlannedLink *> *plannedLinks = [NSMutableArray new];
    void (^planLink)(NSString *, NSString *, NSString *) = ^(NSString *path, NSString *target, NSString *stageTag) {
        WQFixIPCCPlannedLink *item = [WQFixIPCCPlannedLink new];
        item.path = path;
        item.targetPath = target;
        item.stageTag = stageTag;
        [plannedLinks addObject:item];
    };

    planLink([bundleLinksDir stringByAppendingPathComponent:@"CarrierDefault.bundle"], cfg.defaultBundleSymlinkTarget, @"B2");
    if (sim1Code) {
        planLink([bundleLinksDir stringByAppendingPathComponent:@"Carrier1Bundle.bundle"], sim1BundleTarget, @"B3_Carrier1");
        planLink([bundleLinksDir stringByAppendingPathComponent:@"Operator1Bundle.bundle"], sim1BundleTarget, @"B3_Operator1");
    }
    if (sim2Code) {
        planLink([bundleLinksDir stringByAppendingPathComponent:@"Carrier2Bundle.bundle"], sim2BundleTarget, @"B4_Carrier2");
        planLink([bundleLinksDir stringByAppendingPathComponent:@"Operator2Bundle.bundle"], sim2BundleTarget, @"B4_Operator2");
    }
    if (sim1Code) {
        planLink([preferencesDir stringByAppendingPathComponent:@"com.apple.carrier_1.plist"], sim1OverlayTarget, @"B5_carrier1");
        planLink([preferencesDir stringByAppendingPathComponent:@"com.apple.operator_1.plist"], sim1OverlayTarget, @"B5_operator1");
    }
    if (sim2Code) {
        planLink([preferencesDir stringByAppendingPathComponent:@"com.apple.carrier_2.plist"], sim2OverlayTarget, @"B6_carrier2");
        planLink([preferencesDir stringByAppendingPathComponent:@"com.apple.operator_2.plist"], sim2OverlayTarget, @"B6_operator2");
    }

    for (WQFixIPCCPlannedLink *link in plannedLinks) {
        struct stat st;
        int err = 0;
        if (wq_ipcc_lstat(link.path, &st, &err)) {
            if (!S_ISLNK(st.st_mode)) {
                result.errorText = [NSString stringWithFormat:@"Safety refusal: %@ is a real file or directory (not a symlink) and will not be deleted.", link.path];
                result.summaryText = result.errorText;
                return result;
            }
            NSString *oldTarget = nil;
            if (!wq_ipcc_readlink(link.path, &oldTarget, &err)) {
                result.errorText = [NSString stringWithFormat:@"Cannot read existing symlink %@: %@", link.path, wq_ipcc_errno(err)];
                result.summaryText = result.errorText;
                return result;
            }
            link.existed = YES;
            link.oldTarget = oldTarget;
        } else if (err != ENOENT) {
            result.errorText = [NSString stringWithFormat:@"Cannot inspect %@: %@", link.path, wq_ipcc_errno(err)];
            result.summaryText = result.errorText;
            return result;
        }
    }

    // 3. Capture current permissions & write durable backup before any mutation.
    struct stat blBefore, prefBefore;
    int permErr = 0;
    if (!wq_ipcc_lstat(bundleLinksDir, &blBefore, &permErr)) {
        result.errorText = [NSString stringWithFormat:@"%@: %@", bundleLinksDir, wq_ipcc_errno(permErr)];
        result.summaryText = result.errorText;
        return result;
    }
    if (!wq_ipcc_lstat(preferencesDir, &prefBefore, &permErr)) {
        result.errorText = [NSString stringWithFormat:@"%@: %@", preferencesDir, wq_ipcc_errno(permErr)];
        result.summaryText = result.errorText;
        return result;
    }
    mode_t bundleLinksOrigMode = blBefore.st_mode & 07777;
    mode_t preferencesOrigMode = prefBefore.st_mode & 07777;

    NSString *backupPath = nil;
    NSString *backupErr = nil;
    if (!wq_ipcc_write_backup(cfg.backupRoot, sim1Code, sim2Code,
                              bundleLinksDir, bundleLinksOrigMode,
                              preferencesDir, preferencesOrigMode,
                              carrierDir, carrierDirExisted,
                              defaultSrc, defaultDst, !defaultAlreadyMoved,
                              plannedLinks, &backupPath, &backupErr)) {
        result.errorText = [NSString stringWithFormat:@"Backup failed: %@", backupErr ?: @"unknown error"];
        result.summaryText = result.errorText;
        return result;
    }
    result.backupPath = backupPath;
    wq_log(@"fix-ipcc: backup saved at %@", backupPath);

    // 4. Execute mutations with automatic rollback on any failure.
    BOOL bundleLinksModeChanged = NO;
    BOOL preferencesModeChanged = NO;
    BOOL createdCarrierDir = NO;
    BOOL movedDefault = NO;
    NSMutableArray<WQFixIPCCPlannedLink *> *appliedLinks = [NSMutableArray new];
    __block NSString *stepError = nil;

    BOOL (^runStep)(BOOL (^block)(NSString **)) = ^BOOL(BOOL (^block)(NSString **)) {
        NSString *err = nil;
        if (!block(&err)) {
            stepError = err ?: @"unknown error";
            return NO;
        }
        return YES;
    };

    BOOL ok = YES;

    // Unlock BundleLinks & Preferences if previously locked without owner write bit.
    if (ok && (bundleLinksOrigMode & S_IWUSR) == 0) {
        ok = runStep(^BOOL(NSString **err) {
            return wq_ipcc_chmod_dir(bundleLinksDir, bundleLinksOrigMode | S_IWUSR, err);
        });
        if (ok) bundleLinksModeChanged = YES;
    }
    if (ok && (preferencesOrigMode & S_IWUSR) == 0) {
        ok = runStep(^BOOL(NSString **err) {
            return wq_ipcc_chmod_dir(preferencesDir, preferencesOrigMode | S_IWUSR, err);
        });
        if (ok) preferencesModeChanged = YES;
    }

    // B1: Create Carrier dir and move Default.bundle if not already moved.
    if (ok && !carrierDirExisted) {
        ok = runStep(^BOOL(NSString **err) {
            WQ_IPCC_HOOK(@"B1_mkdir");
            return wq_ipcc_mkdir(carrierDir, 0755, err);
        });
        if (ok) createdCarrierDir = YES;
    }
    if (ok && !defaultAlreadyMoved) {
        ok = runStep(^BOOL(NSString **err) {
            WQ_IPCC_HOOK(@"B1_move");
            return wq_ipcc_move_item(defaultSrc, defaultDst, err);
        });
        if (ok) movedDefault = YES;
    }

    // B2 - B6: Replace symlinks.
    for (WQFixIPCCPlannedLink *link in plannedLinks) {
        if (!ok) break;
        ok = runStep(^BOOL(NSString **err) {
            WQ_IPCC_HOOK(link.stageTag);
            BOOL unlinkedOld = NO;
            BOOL replaced = wq_ipcc_replace_symlink(link.path, link.targetPath, &unlinkedOld, err);
            if (replaced || unlinkedOld) {
                // Record even if symlinkat failed after unlinkat so rollback restores oldTarget.
                [appliedLinks addObject:link];
            }
            return replaced;
        });
    }

    // B7: Remove write permissions on BundleLinks & Preferences, preserving read and execute bits.
    mode_t bundleLinksLockedMode = bundleLinksOrigMode & ~(mode_t)(S_IWUSR | S_IWGRP | S_IWOTH);
    mode_t preferencesLockedMode = preferencesOrigMode & ~(mode_t)(S_IWUSR | S_IWGRP | S_IWOTH);

    if (ok) {
        ok = runStep(^BOOL(NSString **err) {
            WQ_IPCC_HOOK(@"B7_bundleLinks");
            return wq_ipcc_chmod_dir(bundleLinksDir, bundleLinksLockedMode, err);
        });
        if (ok) bundleLinksModeChanged = YES;
    }
    if (ok) {
        ok = runStep(^BOOL(NSString **err) {
            WQ_IPCC_HOOK(@"B7_preferences");
            return wq_ipcc_chmod_dir(preferencesDir, preferencesLockedMode, err);
        });
        if (ok) preferencesModeChanged = YES;
    }

    // 5. Post-change verification (must succeed before reporting success).
    NSMutableDictionary<NSString *, NSString *> *verified = [NSMutableDictionary new];
    if (ok) {
        ok = runStep(^BOOL(NSString **err) {
            WQ_IPCC_HOOK(@"verify");
            struct stat st;
            int ferr = 0;
            if (!wq_ipcc_stat_followed(defaultDst, &st, &ferr)) {
                if (err) *err = [NSString stringWithFormat:@"Verification failed for %@: %@", defaultDst, wq_ipcc_errno(ferr)];
                return NO;
            }
            for (WQFixIPCCPlannedLink *link in plannedLinks) {
                if (!wq_ipcc_verify_symlink(link.path, link.targetPath, err)) return NO;
                verified[link.path] = link.targetPath;
            }
            struct stat blAfter, prefAfter;
            if (!wq_ipcc_lstat(bundleLinksDir, &blAfter, &ferr) ||
                (blAfter.st_mode & (S_IWUSR | S_IWGRP | S_IWOTH)) != 0 ||
                (blAfter.st_mode & 07555) != (bundleLinksOrigMode & 07555)) {
                if (err) *err = [NSString stringWithFormat:@"Verification failed: BundleLinks permissions are %03o", (unsigned)(blAfter.st_mode & 0777)];
                return NO;
            }
            if (!wq_ipcc_lstat(preferencesDir, &prefAfter, &ferr) ||
                (prefAfter.st_mode & (S_IWUSR | S_IWGRP | S_IWOTH)) != 0 ||
                (prefAfter.st_mode & 07555) != (preferencesOrigMode & 07555)) {
                if (err) *err = [NSString stringWithFormat:@"Verification failed: Preferences permissions are %03o", (unsigned)(prefAfter.st_mode & 0777)];
                return NO;
            }
            return YES;
        });
    }

    if (!ok) {
        NSString *rbErr = nil;
        BOOL rolledBack = wq_ipcc_apply_rollback(bundleLinksDir, bundleLinksOrigMode, bundleLinksModeChanged,
                                                 preferencesDir, preferencesOrigMode, preferencesModeChanged,
                                                 carrierDir, createdCarrierDir,
                                                 defaultSrc, defaultDst, movedDefault,
                                                 appliedLinks, &rbErr);
        result.success = NO;
        result.rolledBack = rolledBack;
        result.rollbackError = rbErr;
        result.errorText = stepError ?: @"Fix IPCC failed";
        result.summaryText = rolledBack
            ? [NSString stringWithFormat:@"%@\n\n%@", result.errorText, WQLocalized(@"All changes were rolled back.")]
            : [NSString stringWithFormat:@"%@\n\n%@: %@", result.errorText, WQLocalized(@"Rollback failed"), rbErr ?: @"unknown error"];
        wq_log(@"fix-ipcc: failed (%@), rollback=%@", result.errorText, rolledBack ? @"OK" : rbErr);
        return result;
    }

    result.success = YES;
    result.verifiedSymlinks = verified;

    NSMutableArray<NSString *> *lines = [NSMutableArray new];
    [lines addObject:WQLocalized(@"Fix IPCC completed and verified.")];
    if (sim1Code) [lines addObject:[NSString stringWithFormat:@"SIM 1: %@", sim1Code]];
    if (sim2Code) [lines addObject:[NSString stringWithFormat:@"SIM 2: %@", sim2Code]];
    [lines addObject:[NSString stringWithFormat:@"%@: %lu", WQLocalized(@"Verified symlinks"), (unsigned long)verified.count]];
    [lines addObject:[NSString stringWithFormat:@"%@: %@", WQLocalized(@"Backup"), backupPath]];
    result.summaryText = [lines componentsJoinedByString:@"\n"];
    wq_log(@"fix-ipcc: succeeded (sim1=%@, sim2=%@, links=%lu)", sim1Code ?: @"-", sim2Code ?: @"-", (unsigned long)verified.count);
    return result;
}
