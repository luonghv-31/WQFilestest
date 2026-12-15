//
//  WQFixIPCC.h
//  WQ Files
//
//  Fix IPCC carrier bundle symlink & permission workflow.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, WQIPCCCarrierStatus) {
    WQIPCCCarrierEmpty = 0,
    WQIPCCCarrierValid = 1,
    WQIPCCCarrierInvalid = 2,
};

// Parses a carrier name (case-insensitive, trimmed):
//   vina    -> 45202
//   mobi    -> 45201
//   viettel -> 45204
// Empty/whitespace returns nil with *status = WQIPCCCarrierEmpty.
// Any other non-empty text returns nil with *status = WQIPCCCarrierInvalid.
NSString *_Nullable WQIPCCCarrierCodeForInput(NSString *_Nullable rawInput, WQIPCCCarrierStatus *_Nullable status);

@interface WQFixIPCCConfig : NSObject
@property (nonatomic, copy) NSString *carrierBundleRoot;
@property (nonatomic, copy) NSString *defaultBundleSymlinkTarget;
@property (nonatomic, copy) NSString *systemCarrierBundlesRoot;
@property (nonatomic, copy) NSString *backupRoot;
+ (instancetype)defaultConfig;
@end

@interface WQFixIPCCResult : NSObject
@property (nonatomic, assign) BOOL success;
@property (nonatomic, assign) BOOL noOp;
@property (nonatomic, assign) BOOL rolledBack;
@property (nonatomic, copy, nullable) NSString *errorText;
@property (nonatomic, copy, nullable) NSString *rollbackError;
@property (nonatomic, copy, nullable) NSString *backupPath;
@property (nonatomic, copy, nullable) NSString *sim1Code;
@property (nonatomic, copy, nullable) NSString *sim2Code;
@property (nonatomic, copy) NSDictionary<NSString *, NSString *> *verifiedSymlinks;
@property (nonatomic, copy) NSString *summaryText;
@end

// Executes the full Fix IPCC process (B1-B7) with pre-flight validation,
// backup, rollback on failure, and post-change verification.
WQFixIPCCResult *WQFixIPCCExecute(NSString *_Nullable sim1Input,
                                  NSString *_Nullable sim2Input,
                                  WQFixIPCCConfig *_Nullable config);

// Restores a saved Fix IPCC backup plist created before a run.
BOOL WQFixIPCCRestoreBackup(NSString *backupPath,
                            WQFixIPCCConfig *_Nullable config,
                            NSString *_Nullable *_Nullable errorText);

NS_ASSUME_NONNULL_END
