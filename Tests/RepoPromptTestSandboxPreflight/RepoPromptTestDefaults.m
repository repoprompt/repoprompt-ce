#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#include <stdlib.h>

static const void *installationKey(void) {
    // Selectors are process-wide, even when two bundles link their own copy of this file.
    return (const void *)sel_registerName("rp_test_isolated_standard_defaults");
}

bool rp_test_is_isolated_defaults(const void *defaults) {
    return defaults && defaults == (__bridge const void *)objc_getAssociatedObject([NSUserDefaults class], installationKey());
}

// Only the guarded test bundle redirects standard defaults. A killed loader may leave
// its suite behind, but neither discovery nor the next test process reuses its name.
bool rp_test_install_defaults(void) {
    @autoreleasepool {
        Class host = [NSUserDefaults class];
        @synchronized (host) {
            // A second guarded bundle in the same process must not split existing references.
            const void *key = installationKey();
            NSUserDefaults *installed = objc_getAssociatedObject(host, key);
            if (installed) {
                return [NSUserDefaults standardUserDefaults] == installed;
            }

            Method accessor = class_getClassMethod(host, @selector(standardUserDefaults));
            NSString *suite = [@"RepoPromptTests." stringByAppendingString:NSUUID.UUID.UUIDString];
            NSUserDefaults *defaults = [[NSUserDefaults alloc] initWithSuiteName:suite];
            if (!accessor || !defaults || atexit_b(^{
                @autoreleasepool {
                    [defaults removePersistentDomainForName:suite];
                }
            }) != 0) {
                return false;
            }

            IMP replacement = imp_implementationWithBlock(^NSUserDefaults *(id __unused receiver) {
                return defaults;
            });
            if (!replacement) {
                return false;
            }
            method_setImplementation(accessor, replacement);
            if ([NSUserDefaults standardUserDefaults] != defaults) {
                return false;
            }

            // Check the write target independently, not just a read back through the accessor.
            NSString *probe = NSUUID.UUID.UUIDString;
            [defaults setObject:probe forKey:probe];
            bool verified = [[[defaults persistentDomainForName:suite] objectForKey:probe] isEqual:probe];
            [defaults removeObjectForKey:probe];
            if (verified) {
                objc_setAssociatedObject(host, key, defaults, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
            return verified;
        }
    }
}
