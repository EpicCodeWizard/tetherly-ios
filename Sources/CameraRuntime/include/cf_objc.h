#pragma once

// Objective-C exception barrier for the KVC editor: Swift can't catch NSException.
#if __OBJC__
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

NSString *_Nullable cf_objc_try(void (NS_NOESCAPE ^block)(void));

NS_ASSUME_NONNULL_END
#endif
