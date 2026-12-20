#import "cf_objc.h"

NSString *_Nullable cf_objc_try(void (NS_NOESCAPE ^block)(void)) {
    @try {
        block();
        return nil;
    } @catch (NSException *e) {
        return [NSString stringWithFormat:@"%@: %@", e.name, e.reason ?: @"(no reason)"];
    } @catch (id other) {
        return [NSString stringWithFormat:@"non-NSException: %@", other];
    }
}
