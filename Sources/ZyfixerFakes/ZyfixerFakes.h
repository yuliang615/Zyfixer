#import <Foundation/Foundation.h>
#import "AppleSharedDataBridge.h"

NS_ASSUME_NONNULL_BEGIN

@protocol ZFFakeDelegate <NSObject>
- (void)appleSetMarkedText:(NSString *)text selectedRange:(NSRange)range;
- (void)appleInsertText:(NSString *)text;
- (void)appleShowCandidates:(NSArray *)candidates;
- (void)appleHideCandidates;
- (BOOL)appleCandidateCommand:(NSString *)command number:(NSInteger)n;
- (void)appleAskedUnprepared:(NSString *)selectorName asked:(NSString *)whom;
- (void)appleSelectSortingMode:(nullable id)mode;
- (BOOL)appleWindowIsExpandable;
@end

@interface ZFFakeDocument : NSObject
@property (nonatomic, readonly) NSString *documentText;
@property (nonatomic, readonly) NSRange selection;
@property (nonatomic, readonly) NSRange markedRange;
@property (nonatomic, copy) NSString *bundleIdentifier;

@property (nonatomic, readonly) NSArray *cellNotes;
@property (nonatomic, readonly) NSRange lastCommittedRange;
- (void)setRange:(NSRange)r notes:(NSArray *)notesList;
- (BOOL)applyUnhandledKey:(unsigned short)keyCode characters:(NSString *)characters
                  shiftPressed:(BOOL)shiftPressed;

- (BOOL)resetDocumentLeft:(NSString *)left right:(NSString *)right cursorAt:(NSUInteger)cursorPos selectionLength:(NSUInteger)selectionLength;
- (nullable NSString *)differenceFromLeft:(NSString *)left right:(NSString *)right cursor:(NSUInteger)cursor;
@property (nonatomic) BOOL reportsCursorNotFound;
@property (nonatomic, readonly) NSUInteger paddingLength;
@property (nonatomic, readonly, copy, nullable) NSString *lastKeyboardOverride;
@end

@interface ZFFakeCandidatePanel : NSObject
@property (nonatomic) BOOL visible;
@property (nonatomic) BOOL expanded;
@property (nonatomic, strong, nullable) id focusedCandidate;
@property (nonatomic) NSUInteger panelType;
@property (nonatomic, copy, nullable) NSArray *sortingModes;
@property (nonatomic, strong, nullable) id selectedSortingMode;
@property (nonatomic, readonly) NSUInteger sortingBarSelectedIndex;
@property (nonatomic, readonly) BOOL hasSortingBar;
- (void)replaceWithFreshPanel;
- (void)collapse;
- (void)clickSortingBarAtIndex:(NSUInteger)index;
@property (nonatomic, readonly) CGFloat fontSize;
@property (nonatomic, readonly, strong, nullable) id titleAttributes;
@end

@interface ZFFakeController : NSObject
@property (nonatomic, weak) id<ZFFakeDelegate> delegate;
@property (nonatomic, readonly) ZFFakeDocument *client;
@property (nonatomic, readonly) ZFFakeCandidatePanel *candidatePanel;
@property (nonatomic) BOOL incrementalSearchContext;
@property (nonatomic) NSUInteger menuOptions;
@property (nonatomic, readonly, strong, nullable) id lastCandidateListDictionary;
@end

@interface ZFAppleCandidateLayout : NSObject
+ (nullable NSDictionary<NSString *, id> *)layoutListDictionary:(id)listDictionary
                                                     fontSize:(CGFloat)fontSize
                                              titleAttributes:(nullable NSDictionary *)titleAttributes
                                                        error:(NSString * _Nullable * _Nullable)error;
@end

FOUNDATION_EXPORT BOOL ZFPerformCatchingException(void (NS_NOESCAPE ^block)(void),
                                                  NSString * _Nullable * _Nullable caughtException);

NS_ASSUME_NONNULL_END
