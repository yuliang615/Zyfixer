#import "AppleSharedDataBridge.h"
#import <AppKit/AppKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <dlfcn.h>

static NSString *const kRapidUpdateAssetType = @"com.apple.MobileAsset.MecabraDictionaryRapidUpdates";
static NSString *const kRapidUpdateAssetDir = @"/System/Library/AssetsV2/com_apple_MobileAsset_MecabraDictionaryRapidUpdates";

static NSArray *buildAssetsFromDisk(NSString *languageID, NSMutableArray<NSString *> *missingReasons) {
    Class assetClass = NSClassFromString(@"DDSAsset");
    SEL initSel = NSSelectorFromString(@"initWithAttributes:localURL:");
    if (!assetClass || ![assetClass instancesRespondToSelector:initSel]) {
        [missingReasons addObject:@"這個版本的 macOS 裡建不出資產（DDSAsset 沒有 initWithAttributes:localURL:，系統改過了）"];
        return nil;
    }
    NSString *baseLocale = [languageID componentsSeparatedByString:@"_"].firstObject ?: languageID;
    NSMutableArray *resultVal = [NSMutableArray array];
    NSError *errMsg = nil;
    NSArray *entryNames = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:kRapidUpdateAssetDir error:&errMsg];
    if (!entryNames) {
        BOOL dirMissing = [errMsg.domain isEqual:NSCocoaErrorDomain] && errMsg.code == NSFileReadNoSuchFileError;
        [missingReasons addObject:dirMissing
            ? [NSString stringWithFormat:@"硬碟上沒有 %@（這台還沒收到過詞典快速更新）", kRapidUpdateAssetDir]
            : [NSString stringWithFormat:@"讀不到 %@（%@）", kRapidUpdateAssetDir, errMsg.localizedDescription ?: @"?"]];
    }
    NSMutableArray<NSString *> *unreadablePlists = [NSMutableArray array];
    for (NSString *nameVal in [entryNames sortedArrayUsingSelector:@selector(compare:)]) {
        if (![nameVal hasSuffix:@".asset"]) continue;
        NSString *folderPath = [kRapidUpdateAssetDir stringByAppendingPathComponent:nameVal];
        NSDictionary *detailText = [NSDictionary dictionaryWithContentsOfFile:[folderPath stringByAppendingPathComponent:@"Info.plist"]];
        NSDictionary *rawProps = detailText[@"MobileAssetProperties"];
        if (![rawProps isKindOfClass:NSDictionary.class]) { [unreadablePlists addObject:nameVal]; continue; }
        NSString *assetLocale = rawProps[@"AssetLocale"];
        if (![assetLocale isEqual:languageID] && ![assetLocale isEqual:baseLocale]) continue;
        NSMutableDictionary *props = [rawProps mutableCopy];
        props[@"AssetType"] = kRapidUpdateAssetType;
        NSURL *posVal = [NSURL fileURLWithPath:[folderPath stringByAppendingPathComponent:@"AssetData"] isDirectory:YES];
        id assetObj = ((id (*)(id, SEL, id, id))objc_msgSend)([assetClass alloc], initSel, props, posVal);
        if (assetObj) [resultVal addObject:assetObj];
    }
    if (unreadablePlists.count) {
        [missingReasons addObject:[NSString stringWithFormat:@"%lu 份的說明檔（Info.plist 裡的 MobileAssetProperties）讀不到：%@",
                            (unsigned long)unreadablePlists.count, [unreadablePlists componentsJoinedByString:@"、"]]];
    }
    return resultVal;
}

NSString *ZFFillRapidUpdateAssets(ZFSameDataReport report) {
    dlopen("/System/Library/PrivateFrameworks/DataDeliveryServices.framework/DataDeliveryServices", RTLD_NOW);
    dlopen("/System/Library/PrivateFrameworks/TextInputCore.framework/TextInputCore", RTLD_NOW);
    Class managerClass = NSClassFromString(@"TIAssetManager");
    SEL querySel = NSSelectorFromString(@"_ddsAssetsForAssetType:languageIdentifier:cachedOnly:");
    Method objcMethod = managerClass ? class_getInstanceMethod(managerClass, querySel) : NULL;
    if (!objcMethod || !NSClassFromString(@"DDSAsset")) return @"這個版本的 macOS 裡找不到資產查詢那一段（系統改過了），詞典快速更新補不上";
    IMP originalVal = method_getImplementation(objcMethod);
    method_setImplementation(objcMethod, imp_implementationWithBlock(^NSArray *(id selfObj, NSString *kind, NSString *languageID, BOOL cachedOnly) {
        NSArray *serviceAnswer = ((NSArray * (*)(id, SEL, id, id, BOOL))originalVal)(selfObj, querySel, kind, languageID, cachedOnly);
        if (serviceAnswer.count || ![kind isEqual:kRapidUpdateAssetType]) return serviceAnswer;
        NSMutableArray<NSString *> *missingReasons = [NSMutableArray array];
        NSArray *supplemented = buildAssetsFromDisk(languageID, missingReasons) ?: @[];
        NSString *reportMessage = [NSString stringWithFormat:@"詞典快速更新：系統的資產查詢沒有回答我們（它只回答帶蘋果許可的程式），照硬碟上的說明檔補了 %lu 份（語言 %@）%@",
                        (unsigned long)supplemented.count, languageID ?: @"?",
                        missingReasons.count ? [@"；沒補上的原因：" stringByAppendingString:[missingReasons componentsJoinedByString:@"；"]] : @""];
        NSString *resultVal = [NSString stringWithFormat:@"%lu｜%@", (unsigned long)supplemented.count, [missingReasons componentsJoinedByString:@"；"]];
        static NSString *lastSummaryKey = nil;
        static NSObject *summaryLock = nil;
        static dispatch_once_t onceToken;
        dispatch_once(&onceToken, ^{ summaryLock = [NSObject new]; });
        @synchronized (summaryLock) {
            if ([resultVal isEqual:lastSummaryKey]) return supplemented;
            lastSummaryKey = resultVal;
        }
        if (report) report(reportMessage);
        return supplemented;
    }));
    return nil;
}

NSString *ZFFillTextReplacements(ZFSameDataReport report) {
    dlopen("/System/Library/PrivateFrameworks/KeyboardServices.framework/KeyboardServices", RTLD_NOW);
    Class storeClass = NSClassFromString(@"_KSTextReplacementClientStore");
    Class entryClass = NSClassFromString(@"_KSTextReplacementEntry");
    SEL querySel = NSSelectorFromString(@"queryTextReplacementsWithCallback:");
    Method objcMethod = storeClass ? class_getInstanceMethod(storeClass, querySel) : NULL;
    if (!objcMethod || !entryClass) return @"這個版本的 macOS 裡找不到文字替代的查詢（系統改過了），文字替代補不上";
    __block NSDictionary *publicReplacements = @{};
    void (^queryOnce)(void) = ^{ publicReplacements = [[NSSpellChecker sharedSpellChecker] userReplacementsDictionary] ?: @{}; };
    if (NSThread.isMainThread) queryOnce(); else dispatch_sync(dispatch_get_main_queue(), queryOnce);
    IMP originalVal = method_getImplementation(objcMethod);
    method_setImplementation(objcMethod, imp_implementationWithBlock(^(id selfObj, void (^callback)(NSArray *, BOOL)) {
        __block NSUInteger serviceCount = 0;
        void (^wrappedCallback)(NSArray *, BOOL) = ^(NSArray *batch, BOOL isLastBatch) {
            serviceCount += batch.count;
            if (!isLastBatch || serviceCount > 0 || publicReplacements.count == 0) { if (callback) callback(batch, isLastBatch); return; }
            NSMutableArray *supplemented = [NSMutableArray arrayWithArray:batch ?: @[]];
            for (NSString *shortcut in [publicReplacements.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
                @try {
                    id entry = [entryClass new];
                    if (!entry) continue;
                    [entry setValue:publicReplacements[shortcut] forKey:@"phrase"];
                    [entry setValue:shortcut forKey:@"shortcut"];
                    [supplemented addObject:entry];
                } @catch (NSException *exception) {
                    continue;
                }
            }
            if (report) report([NSString stringWithFormat:@"文字替代：系統的文字替代服務給了 0 筆（它只回答帶蘋果許可的程式），改用系統公開的拼字檢查元件給的 %lu 筆",
                            (unsigned long)supplemented.count]);
            if (callback) callback(supplemented, YES);
        };
        ((void (*)(id, SEL, id))originalVal)(selfObj, querySel, wrappedCallback);
    }));
    return nil;
}
