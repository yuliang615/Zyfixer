#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef void (^ZFSameDataReport)(NSString *message);

NSString *_Nullable ZFFillRapidUpdateAssets(ZFSameDataReport _Nullable report);

NSString *_Nullable ZFFillTextReplacements(ZFSameDataReport _Nullable report);

NS_ASSUME_NONNULL_END
