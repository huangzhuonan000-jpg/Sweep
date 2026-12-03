#pragma once
#ifdef __OBJC__
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN
// Swift URL bridges file-reference URLs back to paths. Keep the Finder input
// as a native NSURL until AppKit accepts the operation.
void MCRecycleReference(NSString *identity, NSString *expectedPath,
                        void (^completion)(NSURL * _Nullable destination, NSError * _Nullable error));
BOOL MCTrashReference(NSString *identity, NSString *expectedPath, NSURL * _Nullable * _Nonnull destination, NSError * _Nullable * _Nonnull error) __attribute__((swift_error(none)));
NSString * _Nullable MCPackagedWorkerDigest(void);
NS_ASSUME_NONNULL_END
#endif
