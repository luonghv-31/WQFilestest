#define WQ_ACCESS_TESTING 1
#import "../WQAccess.m"
#import "../WQFixIPCC.m"
#include <stdlib.h>
#include <sys/stat.h>

SecTaskRef SecTaskCreateFromSelf(CFAllocatorRef allocator) { (void)allocator; return NULL; }
CFTypeRef SecTaskCopyValueForEntitlement(SecTaskRef task, CFStringRef entitlement, CFErrorRef *error)
{ (void)task; (void)entitlement; (void)error; return NULL; }

static void check(BOOL ok, NSString *name)
{
    if (!ok) {
        fprintf(stderr, "FAIL: %s (errno %d: %s)\n", name.UTF8String, errno, strerror(errno));
        exit(1);
    }
    printf("PASS: %s\n", name.UTF8String);
}

static void mk_dir(NSString *path, mode_t mode)
{
    NSFileManager *fm = NSFileManager.defaultManager;
    check([fm createDirectoryAtPath:path withIntermediateDirectories:YES attributes:nil error:nil],
          [@"mkdir " stringByAppendingString:path.lastPathComponent]);
    check(chmod(path.fileSystemRepresentation, mode) == 0,
          [@"chmod " stringByAppendingString:path.lastPathComponent]);
}

static void put_file(NSString *path, NSString *text)
{
    NSData *d = [text dataUsingEncoding:NSUTF8StringEncoding];
    check([d writeToFile:path atomically:YES], [@"write " stringByAppendingString:path.lastPathComponent]);
}

static void put_link(NSString *path, NSString *target)
{
    unlink(path.fileSystemRepresentation);
    check(symlink(target.fileSystemRepresentation, path.fileSystemRepresentation) == 0,
          [@"symlink " stringByAppendingString:path.lastPathComponent]);
}

static NSString *read_link(NSString *path)
{
    char buf[PATH_MAX + 1];
    ssize_t n = readlink(path.fileSystemRepresentation, buf, sizeof(buf) - 1);
    if (n < 0) return nil;
    buf[n] = '\0';
    return @(buf);
}

static mode_t get_mode(NSString *path)
{
    struct stat st;
    check(lstat(path.fileSystemRepresentation, &st) == 0, [@"lstat " stringByAppendingString:path.lastPathComponent]);
    return st.st_mode & 07777;
}

static BOOL is_symlink(NSString *path)
{
    struct stat st;
    return lstat(path.fileSystemRepresentation, &st) == 0 && S_ISLNK(st.st_mode);
}

int main(void)
{
    @autoreleasepool {
        // 1. Input parsing tests
        WQIPCCCarrierStatus status = WQIPCCCarrierInvalid;
        check([WQIPCCCarrierCodeForInput(@"vina", &status) isEqualToString:@"45202"] && status == WQIPCCCarrierValid, @"vina -> 45202");
        check([WQIPCCCarrierCodeForInput(@"  ViNa \n", &status) isEqualToString:@"45202"] && status == WQIPCCCarrierValid, @"case-insensitive & trimmed vina");
        check([WQIPCCCarrierCodeForInput(@"MOBI", &status) isEqualToString:@"45201"] && status == WQIPCCCarrierValid, @"MOBI -> 45201");
        check([WQIPCCCarrierCodeForInput(@"\tVietTel ", &status) isEqualToString:@"45204"] && status == WQIPCCCarrierValid, @"VietTel -> 45204");
        check(WQIPCCCarrierCodeForInput(@"", &status) == nil && status == WQIPCCCarrierEmpty, @"empty -> Empty");
        check(WQIPCCCarrierCodeForInput(@"   \t ", &status) == nil && status == WQIPCCCarrierEmpty, @"whitespace -> Empty");
        check(WQIPCCCarrierCodeForInput(nil, &status) == nil && status == WQIPCCCarrierEmpty, @"nil -> Empty");
        check(WQIPCCCarrierCodeForInput(@"45202", &status) == nil && status == WQIPCCCarrierInvalid, @"numeric MCC/MNC rejected");
        check(WQIPCCCarrierCodeForInput(@"vinaphone", &status) == nil && status == WQIPCCCarrierInvalid, @"unknown carrier rejected");

        NSFileManager *fm = NSFileManager.defaultManager;
        NSString *base = [WQCanonicalVarPath(NSTemporaryDirectory().stringByResolvingSymlinksInPath)
                          stringByAppendingPathComponent:[@"WQFixIPCCTests-" stringByAppendingString:NSUUID.UUID.UUIDString]];
        mk_dir(base, 0755);
        wq_test_backup_root = [base stringByAppendingPathComponent:@"AppFileBackups"];
        wq_test_app_backup_root = [base stringByAppendingPathComponent:@"AppBackups"];

        @try {
            // Setup fixture mimicking iOS directories
            NSString *root = [base stringByAppendingPathComponent:@"Carrier Bundles"];
            NSString *bundleLinks = [root stringByAppendingPathComponent:@"BundleLinks"];
            NSString *preferences = [root stringByAppendingPathComponent:@"Library/Preferences"];
            NSString *overlay = [root stringByAppendingPathComponent:@"Overlay"];
            NSString *sysRoot = [base stringByAppendingPathComponent:@"SystemCarrierBundles"];
            NSString *backupRoot = [base stringByAppendingPathComponent:@"FixIPCCBackups"];

            mk_dir(root, 0755);
            mk_dir(bundleLinks, 0755);
            mk_dir(preferences, 0750);
            mk_dir(overlay, 0755);
            mk_dir(sysRoot, 0755);

            NSString *defaultSrc = [root stringByAppendingPathComponent:@"Default.bundle"];
            mk_dir(defaultSrc, 0755);
            put_file([defaultSrc stringByAppendingPathComponent:@"Info.plist"], @"default");

            // System carrier bundles: 45202 as symlink -> Vinaphone_vn.bundle, 45201 and 45204 as directories
            mk_dir([sysRoot stringByAppendingPathComponent:@"Vinaphone_vn.bundle"], 0755);
            put_link([sysRoot stringByAppendingPathComponent:@"45202"], @"Vinaphone_vn.bundle");
            mk_dir([sysRoot stringByAppendingPathComponent:@"45201"], 0755);
            mk_dir([sysRoot stringByAppendingPathComponent:@"45204"], 0755);

            // Overlay files: multiple matches for 45202, plus non-plist and dir distractors
            put_file([overlay stringByAppendingPathComponent:@"45202_notes.txt"], @"ignore");
            mk_dir([overlay stringByAppendingPathComponent:@"45202_dir.plist"], 0755);
            put_file([overlay stringByAppendingPathComponent:@"device+45202+z.plist"], @"z");
            put_file([overlay stringByAppendingPathComponent:@"device+45202+a.plist"], @"a");
            put_file([overlay stringByAppendingPathComponent:@"device+45204+v.plist"], @"v");
            put_file([overlay stringByAppendingPathComponent:@"device+45201+m.plist"], @"m");

            // Pre-existing symlinks
            put_link([bundleLinks stringByAppendingPathComponent:@"CarrierDefault.bundle"], @"/old/default");
            put_link([bundleLinks stringByAppendingPathComponent:@"Carrier1Bundle.bundle"], @"/old/c1");
            put_link([bundleLinks stringByAppendingPathComponent:@"Operator1Bundle.bundle"], @"/old/o1");
            put_link([bundleLinks stringByAppendingPathComponent:@"Carrier2Bundle.bundle"], @"/old/c2");
            put_link([bundleLinks stringByAppendingPathComponent:@"Operator2Bundle.bundle"], @"/old/o2");
            put_link([preferences stringByAppendingPathComponent:@"com.apple.carrier_1.plist"], @"/old/p_c1");
            put_link([preferences stringByAppendingPathComponent:@"com.apple.operator_1.plist"], @"/old/p_o1");
            put_link([preferences stringByAppendingPathComponent:@"com.apple.carrier_2.plist"], @"/old/p_c2");
            put_link([preferences stringByAppendingPathComponent:@"com.apple.operator_2.plist"], @"/old/p_o2");

            WQFixIPCCConfig *cfg = [WQFixIPCCConfig new];
            cfg.carrierBundleRoot = root;
            cfg.defaultBundleSymlinkTarget = [root stringByAppendingPathComponent:@"Carrier/Default.bundle"];
            cfg.systemCarrierBundlesRoot = sysRoot;
            cfg.backupRoot = backupRoot;

            // 2. Both empty -> no-op
            WQFixIPCCResult *emptyRes = WQFixIPCCExecute(@"  ", @"", cfg);
            check(!emptyRes.success && emptyRes.noOp, @"both empty is no-op");
            check([fm fileExistsAtPath:defaultSrc], @"no-op did not move Default.bundle");
            check([read_link([bundleLinks stringByAppendingPathComponent:@"CarrierDefault.bundle"]) isEqualToString:@"/old/default"],
                  @"no-op did not touch symlinks");

            // 3. Invalid input -> error, no changes
            WQFixIPCCResult *invalidRes = WQFixIPCCExecute(@"vina", @"badcarrier", cfg);
            check(!invalidRes.success && !invalidRes.noOp, @"invalid SIM 2 fails");
            check([fm fileExistsAtPath:defaultSrc], @"invalid input did not move Default.bundle");

            // 4. Full execution: SIM 1 = Vina, SIM 2 = viettel
            WQFixIPCCResult *res1 = WQFixIPCCExecute(@" ViNa ", @"viettel", cfg);
            check(res1.success, @"full Fix IPCC succeeds");
            check(![fm fileExistsAtPath:defaultSrc], @"Default.bundle moved out of root");
            check([fm fileExistsAtPath:[root stringByAppendingPathComponent:@"Carrier/Default.bundle/Info.plist"]],
                  @"Default.bundle present in Carrier/");
            check([read_link([bundleLinks stringByAppendingPathComponent:@"CarrierDefault.bundle"])
                   isEqualToString:cfg.defaultBundleSymlinkTarget], @"B2 CarrierDefault.bundle target");
            check([read_link([bundleLinks stringByAppendingPathComponent:@"Carrier1Bundle.bundle"])
                   isEqualToString:[sysRoot stringByAppendingPathComponent:@"45202"]], @"B3 Carrier1Bundle.bundle -> 45202");
            check([read_link([bundleLinks stringByAppendingPathComponent:@"Operator1Bundle.bundle"])
                   isEqualToString:[sysRoot stringByAppendingPathComponent:@"45202"]], @"B3 Operator1Bundle.bundle -> 45202");
            check([read_link([bundleLinks stringByAppendingPathComponent:@"Carrier2Bundle.bundle"])
                   isEqualToString:[sysRoot stringByAppendingPathComponent:@"45204"]], @"B4 Carrier2Bundle.bundle -> 45204");
            check([read_link([bundleLinks stringByAppendingPathComponent:@"Operator2Bundle.bundle"])
                   isEqualToString:[sysRoot stringByAppendingPathComponent:@"45204"]], @"B4 Operator2Bundle.bundle -> 45204");
            NSString *expectedOverlayDir = [overlay stringByStandardizingPath];
            NSString *expectedOv1 = [expectedOverlayDir stringByAppendingPathComponent:@"device+45202+a.plist"];
            NSString *expectedOv2 = [expectedOverlayDir stringByAppendingPathComponent:@"device+45204+v.plist"];
            check([read_link([preferences stringByAppendingPathComponent:@"com.apple.carrier_1.plist"]) isEqualToString:expectedOv1],
                  @"B5 com.apple.carrier_1.plist -> first matching plist");
            check([read_link([preferences stringByAppendingPathComponent:@"com.apple.operator_1.plist"]) isEqualToString:expectedOv1],
                  @"B5 com.apple.operator_1.plist -> first matching plist");
            check([read_link([preferences stringByAppendingPathComponent:@"com.apple.carrier_2.plist"]) isEqualToString:expectedOv2],
                  @"B6 com.apple.carrier_2.plist");
            check([read_link([preferences stringByAppendingPathComponent:@"com.apple.operator_2.plist"]) isEqualToString:expectedOv2],
                  @"B6 com.apple.operator_2.plist");
            check(get_mode(bundleLinks) == 0555, @"B7 BundleLinks write removed (0755 -> 0555)");
            check(get_mode(preferences) == 0550, @"B7 Preferences write removed, rx preserved (0750 -> 0550)");
            check([fm fileExistsAtPath:res1.backupPath], @"backup plist created");
            check(res1.verifiedSymlinks.count == 9, @"9 verified symlinks recorded");

            // 5. Re-run after directories are write-locked: SIM 1 = mobi, SIM 2 = empty (untouched!)
            WQFixIPCCResult *res2 = WQFixIPCCExecute(@"mobi", @"", cfg);
            check(res2.success, @"re-run on locked folders succeeds");
            check([read_link([bundleLinks stringByAppendingPathComponent:@"Carrier1Bundle.bundle"])
                   isEqualToString:[sysRoot stringByAppendingPathComponent:@"45201"]], @"SIM 1 updated to 45201");
            check([read_link([preferences stringByAppendingPathComponent:@"com.apple.carrier_1.plist"])
                   isEqualToString:[expectedOverlayDir stringByAppendingPathComponent:@"device+45201+m.plist"]], @"SIM 1 plist updated to 45201");
            check([read_link([bundleLinks stringByAppendingPathComponent:@"Carrier2Bundle.bundle"])
                   isEqualToString:[sysRoot stringByAppendingPathComponent:@"45204"]], @"empty SIM 2 left untouched (bundle)");
            check([read_link([preferences stringByAppendingPathComponent:@"com.apple.carrier_2.plist"])
                   isEqualToString:expectedOv2], @"empty SIM 2 left untouched (plist)");
            check(get_mode(bundleLinks) == 0555, @"BundleLinks remains 0555 after re-run");
            check(get_mode(preferences) == 0550, @"Preferences remains 0550 after re-run");

            // 6. Rollback on injected failure mid-operation (B5_operator1)
            wq_fix_ipcc_test_hook = ^BOOL(NSString *stage) {
                return ![stage isEqualToString:@"B5_operator1"];
            };
            WQFixIPCCResult *failRes = WQFixIPCCExecute(@"vina", @"mobi", cfg);
            wq_fix_ipcc_test_hook = nil;
            check(!failRes.success && failRes.rolledBack, @"injected failure triggers rollback");
            check([read_link([bundleLinks stringByAppendingPathComponent:@"Carrier1Bundle.bundle"])
                   isEqualToString:[sysRoot stringByAppendingPathComponent:@"45201"]], @"rollback restored SIM 1 bundle");
            check([read_link([bundleLinks stringByAppendingPathComponent:@"Carrier2Bundle.bundle"])
                   isEqualToString:[sysRoot stringByAppendingPathComponent:@"45204"]], @"rollback restored SIM 2 bundle");
            check([read_link([preferences stringByAppendingPathComponent:@"com.apple.carrier_1.plist"])
                   isEqualToString:[expectedOverlayDir stringByAppendingPathComponent:@"device+45201+m.plist"]], @"rollback restored carrier_1.plist");
            check(get_mode(bundleLinks) == 0555, @"rollback restored BundleLinks 0555");
            check(get_mode(preferences) == 0550, @"rollback restored Preferences 0550");

            // 7. Restore from first backup (restores Default.bundle back to root & original /old/ links)
            NSString *restoreErr = nil;
            check(WQFixIPCCRestoreBackup(res1.backupPath, cfg, &restoreErr), @"restore backup succeeds");
            check([fm fileExistsAtPath:[defaultSrc stringByAppendingPathComponent:@"Info.plist"]], @"restore moved Default.bundle back");
            check(![fm fileExistsAtPath:[root stringByAppendingPathComponent:@"Carrier"]], @"restore removed created Carrier dir");
            check([read_link([bundleLinks stringByAppendingPathComponent:@"CarrierDefault.bundle"]) isEqualToString:@"/old/default"],
                  @"restore put back old CarrierDefault.bundle");
            check(get_mode(bundleLinks) == 0755, @"restore put back BundleLinks 0755");
            check(get_mode(preferences) == 0750, @"restore put back Preferences 0750");

            // 8. Safety: refuse deleting real file
            NSString *c1Path = [bundleLinks stringByAppendingPathComponent:@"Carrier1Bundle.bundle"];
            unlink(c1Path.fileSystemRepresentation);
            put_file(c1Path, @"real file data");
            WQFixIPCCResult *realFileRes = WQFixIPCCExecute(@"vina", @"", cfg);
            check(!realFileRes.success, @"refuses to delete real file at symlink slot");
            check(!is_symlink(c1Path) && [[NSString stringWithContentsOfFile:c1Path encoding:NSUTF8StringEncoding error:nil] isEqualToString:@"real file data"],
                  @"real file preserved untouched");
            check([fm fileExistsAtPath:defaultSrc], @"Default.bundle untouched when safety check fails");
        } @finally {
            wq_fix_ipcc_test_hook = nil;
            [fm removeItemAtPath:base error:nil];
        }

        printf("All WQFixIPCC tests passed.\n");
    }
    return 0;
}
