#import "NativeTrash.h"
#import <AppKit/AppKit.h>
#import <mach-o/getsect.h>
#import <mach-o/dyld.h>

// The digest is linked into the signed, mapped text segment of the GUI process.
// An updated or user-writable bundle cannot change it while an approval is open.
NSString * _Nullable MCPackagedWorkerDigest(void) {
    unsigned long length = 0;
    const struct mach_header_64 *header = (const struct mach_header_64 *)_dyld_get_image_header(0);
    if (!header || header->magic != MH_MAGIC_64) return nil;
    const uint8_t *data = getsectiondata(header, "__TEXT", "__sweep_digest", &length);
    if (!data || length != 64) return nil;
    return [[NSString alloc] initWithBytes:data length:length encoding:NSASCIIStringEncoding];
}

void MCRecycleReference(NSString *identity, NSString *expectedPath,
                        void (^completion)(NSURL *, NSError *)) {
    NSURL *reference = [NSURL URLWithString:identity];
    if (!reference.isFileReferenceURL || ![reference.filePathURL.path isEqualToString:expectedPath]) {
        completion(nil, [NSError errorWithDomain:NSCocoaErrorDomain code:NSFileNoSuchFileError userInfo:nil]);
        return;
    }
    [[NSWorkspace sharedWorkspace] recycleURLs:@[reference] completionHandler:^(NSDictionary<NSURL *,NSURL *> *moved, NSError *error) {
        NSURL *destination = moved.allValues.firstObject;
        completion(destination.filePathURL ?: destination, error);
    }];
}

// Foundation performs the same-volume Trash operation and resolves collisions
// natively, retaining the original name/location for Finder's Put Back.
BOOL MCTrashReference(NSString *identity, NSString *expectedPath, NSURL **destination, NSError **error) {
    NSURL *reference = [NSURL URLWithString:identity];
    if (!reference.isFileReferenceURL || ![reference.filePathURL.path isEqualToString:expectedPath]) {
        if (error) *error = [NSError errorWithDomain:NSCocoaErrorDomain code:NSFileNoSuchFileError userInfo:nil];
        return NO;
    }
    return [NSFileManager.defaultManager trashItemAtURL:reference resultingItemURL:destination error:error];
}
