#import "ZyfixerFakes.h"
#import <AppKit/AppKit.h>
#import <CoreText/CoreText.h>
#import <objc/runtime.h>
#import <objc/message.h>
#include <dlfcn.h>

static NSMethodSignature *findSignature(SEL s) {
    static NSArray *sourceVal;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSMutableArray *a = [NSMutableArray array];
        for (NSString *c in @[@"CIMInputController", @"IMKCandidates", @"IMKInputController"]) {
            Class k = NSClassFromString(c); if (k) [a addObject:k];
        }
        for (NSString *p in @[@"IMKTextInput", @"IMKUnicodeTextInput", @"NSTextInputClient"]) {
            Protocol *q = NSProtocolFromString(p); if (q) [a addObject:q];
        }
        sourceVal = a;
    });
    for (id src in sourceVal) {
        if (object_isClass(src)) {
            NSMethodSignature *m = [(Class)src instanceMethodSignatureForSelector:s];
            if (m) return m;
        } else {
            Protocol *p = (Protocol *)src;
            for (int req = 1; req >= 0; req--) {
                struct objc_method_description d = protocol_getMethodDescription(p, s, req, YES);
                if (d.types) return [NSMethodSignature signatureWithObjCTypes:d.types];
            }
        }
    }
    return [NSMethodSignature signatureWithObjCTypes:"@@:"];
}

@interface ZFFakeDocument ()
@property (nonatomic, weak) id<ZFFakeDelegate> reportTo;
@property (nonatomic) NSMutableString *text;
@property (nonatomic) NSMutableArray *notes;
@property (nonatomic, readwrite) NSRange selection;
@property (nonatomic, readwrite) NSRange markedRange;
@property (nonatomic, readwrite) NSRange lastCommittedRange;
@property (nonatomic) NSUInteger selectionAnchor;
@property (nonatomic) NSUInteger selectionActiveEnd;
@property (nonatomic, readwrite) NSUInteger paddingLength;
@end

@implementation ZFFakeDocument
- (instancetype)init {
    if ((self = [super init])) {
        _text = [NSMutableString string];
        _notes = [NSMutableArray array];
        _markedRange = NSMakeRange(NSNotFound, 0);
        _selection = NSMakeRange(0, 0);
        _lastCommittedRange = NSMakeRange(NSNotFound, 0);
        _bundleIdentifier = @"";
    }
    return self;
}
- (NSString *)documentText { return [_text copy]; }
- (void)overrideKeyboardWithKeyboardNamed:(NSString *)name { _lastKeyboardOverride = [name copy]; }
- (NSArray *)cellNotes { return [_notes copy]; }

- (void)setCursor:(NSRange)r {
    _selection = r;
    _selectionAnchor = r.location;
    _selectionActiveEnd = NSMaxRange(r);
}

static inline BOOL ZFRangeInBounds(NSRange r, NSUInteger len) {
    return r.location <= len && r.length <= len - r.location;
}

- (void)replacement:(NSRange)r intoValue:(NSString *)s {
    NSString *safe = s ?: @"";
    if (!ZFRangeInBounds(r, _text.length)) r = NSMakeRange(MIN(r.location, _text.length), 0);
    if (r.location < _paddingLength) _paddingLength = r.location;
    [_text replaceCharactersInRange:r withString:safe];
    NSMutableArray *emptyValue = [NSMutableArray arrayWithCapacity:safe.length];
    for (NSUInteger k = 0; k < safe.length; k++) [emptyValue addObject:[NSNull null]];
    [_notes replaceObjectsInRange:r withObjectsFromArray:emptyValue];
}

- (void)setRange:(NSRange)r notes:(NSArray *)notesList {
    if (!ZFRangeInBounds(r, _notes.count)) return;
    if (notesList.count != r.length) {
        NSMutableArray *emptyValue = [NSMutableArray arrayWithCapacity:r.length];
        for (NSUInteger k = 0; k < r.length; k++) [emptyValue addObject:[NSNull null]];
        [_notes replaceObjectsInRange:r withObjectsFromArray:emptyValue];
        return;
    }
    [_notes replaceObjectsInRange:r withObjectsFromArray:notesList];
}

- (NSRange)replaceRange { return _markedRange.location != NSNotFound ? _markedRange : _selection; }
- (void)replaceWith:(NSString *)t selectionRange:(NSRange)sel stillComposing:(BOOL)composition {
    NSString *safe = t ?: @"";
    NSRange swapped = [self replaceRange];
    if (!ZFRangeInBounds(swapped, _text.length)) swapped = NSMakeRange(_text.length, 0);
    [self replacement:swapped intoValue:safe];
    _markedRange = (composition && safe.length) ? NSMakeRange(swapped.location, safe.length) : NSMakeRange(NSNotFound, 0);
    NSUInteger selLoc = (sel.location == NSNotFound) ? safe.length : MIN(sel.location, safe.length);
    NSUInteger selLen = (sel.length == NSNotFound) ? 0 : MIN(sel.length, safe.length - selLoc);
    [self setCursor:(composition ? NSMakeRange(swapped.location + selLoc, selLen)
                      : NSMakeRange(swapped.location + safe.length, 0))];
    _lastCommittedRange = (!composition && safe.length) ? NSMakeRange(swapped.location, safe.length) : NSMakeRange(NSNotFound, 0);
}
- (BOOL)applyUnhandledKey:(unsigned short)kc characters:(NSString *)c shiftPressed:(BOOL)shiftPressed {
    if (_markedRange.location != NSNotFound) return YES;
    NSUInteger cursorPos = MIN(_selection.location, _text.length);
    NSRange safeSel = ZFRangeInBounds(_selection, _text.length) ? _selection : NSMakeRange(cursorPos, 0);
    if (kc == 51) {
        if (safeSel.length) { [self replacement:safeSel intoValue:@""]; [self setCursor:NSMakeRange(safeSel.location, 0)]; }
        else if (cursorPos > 0) {
            NSRange r = [_text rangeOfComposedCharacterSequenceAtIndex:cursorPos - 1];
            [self replacement:r intoValue:@""]; [self setCursor:NSMakeRange(r.location, 0)];
        }
        return YES;
    }
    if (kc == 123 || kc == 124) {
        BOOL moveLeft = (kc == 123);
        if (!shiftPressed && safeSel.length) {
            NSUInteger toIdx = moveLeft ? safeSel.location : NSMaxRange(safeSel);
            [self setCursor:NSMakeRange(toIdx, 0)];
            return YES;
        }
        NSUInteger activeEnd = shiftPressed ? MIN(_selectionActiveEnd, _text.length) : cursorPos;
        if (moveLeft) activeEnd = activeEnd > 0 ? [_text rangeOfComposedCharacterSequenceAtIndex:activeEnd - 1].location : 0;
        else      activeEnd = activeEnd < _text.length ? NSMaxRange([_text rangeOfComposedCharacterSequenceAtIndex:activeEnd]) : activeEnd;
        if (shiftPressed) {
            NSUInteger anchor = MIN(_selectionAnchor, _text.length);
            _selectionActiveEnd = activeEnd;
            NSUInteger startIdx = MIN(anchor, activeEnd), endIdx = MAX(anchor, activeEnd);
            _selection = NSMakeRange(startIdx, endIdx - startIdx);
        } else {
            [self setCursor:NSMakeRange(activeEnd, 0)];
        }
        return YES;
    }
    if (kc == 36 || kc == 76) {
        [self replacement:safeSel intoValue:@"\n"]; [self setCursor:NSMakeRange(safeSel.location + 1, 0)];
        return YES;
    }
    if (c.length && [c characterAtIndex:0] >= 0x20 && [c characterAtIndex:0] < 0xF700 && [c characterAtIndex:0] != 0x7f) {
        NSUInteger startIdx = safeSel.location;
        [self replacement:safeSel intoValue:c]; [self setCursor:NSMakeRange(startIdx + c.length, 0)];
        return YES;
    }
    return NO;
}
- (NSString *)differenceFromLeft:(NSString *)left right:(NSString *)right cursor:(NSUInteger)cursor {
    if (_markedRange.location != NSNotFound) return @"我們手上這一份還在組字";
    if (cursor > _text.length) {
        return [NSString stringWithFormat:@"打字程式說游標在第 %lu 格，我們手上這一份只有 %lu 格", (unsigned long)cursor, (unsigned long)_text.length];
    }
    NSUInteger leftLength = MIN(15, cursor);
    if (left.length != leftLength) {
        return [NSString stringWithFormat:@"打字程式回答的左邊不完整（要 %lu 格，給了 %lu 格）", (unsigned long)leftLength, (unsigned long)left.length];
    }
    if (![[_text substringWithRange:NSMakeRange(cursor - leftLength, leftLength)] isEqualToString:left]) return @"游標左邊的字不一樣";
    if (right.length == 0) {
        return (_text.length - cursor) < 15 ? nil : @"打字程式說游標右邊不到十五格，我們手上這一份右邊有十五格以上";
    }
    if (right.length != 15) return @"打字程式回答的右邊不是十五格";
    if ((_text.length - cursor) < 15) return @"打字程式回答了右邊十五格，我們手上這一份右邊不到十五格";
    return [[_text substringWithRange:NSMakeRange(cursor, 15)] isEqualToString:right] ? nil : @"游標右邊的字不一樣";
}
- (BOOL)resetDocumentLeft:(NSString *)left right:(NSString *)right cursorAt:(NSUInteger)cursorPos selectionLength:(NSUInteger)selectionLength {
    if (![self differenceFromLeft:left right:right cursor:cursorPos]) {
        [self setCursor:NSMakeRange(cursorPos, MIN(selectionLength, _text.length - cursorPos))];
        _markedRange = NSMakeRange(NSNotFound, 0);
        _lastCommittedRange = NSMakeRange(NSNotFound, 0);
        return YES;
    }
    NSUInteger padding = cursorPos > left.length ? cursorPos - left.length : 0;
    NSMutableString *wholeText = [NSMutableString stringWithCapacity:padding + left.length + right.length];
    for (NSUInteger k = 0; k < padding; k++) [wholeText appendString:@"￼"];
    [wholeText appendString:left]; [wholeText appendString:right];
    [self replacement:NSMakeRange(0, _text.length) intoValue:wholeText];
    _paddingLength = padding;
    NSUInteger posVal = padding + left.length;
    [self setCursor:NSMakeRange(posVal, MIN(selectionLength, wholeText.length - posVal))];
    _markedRange = NSMakeRange(NSNotFound, 0);
    _lastCommittedRange = NSMakeRange(NSNotFound, 0);
    return NO;
}
- (NSRange)selectedRange { return _reportsCursorNotFound ? NSMakeRange(NSNotFound, NSNotFound) : _selection; }
- (NSInteger)length { return _text.length; }
- (BOOL)supportsUnicode { return YES; }
- (NSArray *)validAttributesForMarkedText { return @[]; }
- (NSInteger)windowLevel { return 0; }
- (NSAttributedString *)attributedSubstringFromRange:(NSRange)r {
    if (!ZFRangeInBounds(r, _text.length)) {
        return [[NSAttributedString alloc] initWithString:@""];
    }
    NSUInteger pad = MIN(_paddingLength, _text.length);
    if (pad > 0 && r.location < pad) {
        NSUInteger end = r.location + r.length;
        if (end <= pad) {
            return nil;
        }
        NSRange realRange = NSMakeRange(pad, end - pad);
        return [[NSAttributedString alloc] initWithString:[_text substringWithRange:realRange]];
    }
    return [[NSAttributedString alloc] initWithString:[_text substringWithRange:r]];
}
- (NSDictionary *)attributesForCharacterIndex:(NSUInteger)i lineHeightRectangle:(NSRect *)rect {
    if (rect) *rect = NSMakeRect(100, 100, 1, 20);
    return @{};
}
- (NSRect)firstRectForCharacterRange:(NSRange)r actualRange:(NSRangePointer)a { return NSMakeRect(100, 100, 1, 20); }
- (NSUInteger)characterIndexForPoint:(NSPoint)p tracking:(NSUInteger)t inMarkedRange:(BOOL *)m { return 0; }
@end

@interface ZFFakeCandidatePanel ()
@property (nonatomic, weak) id<ZFFakeDelegate> reportTo;
@property (nonatomic) BOOL adjustsToTotalCandidateSize;
@property (nonatomic) CGFloat fontSize;
@property (nonatomic, strong, nullable) id titleAttributes;
@end

@implementation ZFFakeCandidatePanel {
    BOOL _hasSortingBar;
    NSUInteger _sortingBarIndex;
}
- (instancetype)init {
    if ((self = [super init])) _panelType = 2;
    return self;
}
- (BOOL)isVisible { return _visible; }
- (BOOL)isExpanded { return _expanded; }
- (NSInteger)alignment { return 0; }
- (void)show:(NSUInteger)hint {}
- (void)setForceNoIncrementalSearchPositioning:(BOOL)b {}
- (void)hide { if (_visible) [_reportTo appleHideCandidates]; }
- (void)deferredHide { [self hide]; }
- (void)moveForward:(id)s { [_reportTo appleCandidateCommand:@"moveForward" number:0]; }
- (void)moveBackward:(id)s { [_reportTo appleCandidateCommand:@"moveBackward" number:0]; }
- (void)moveRight:(id)s { [_reportTo appleCandidateCommand:@"moveForward" number:0]; }
- (void)moveLeft:(id)s { [_reportTo appleCandidateCommand:@"moveBackward" number:0]; }
- (void)moveUp:(id)s { [_reportTo appleCandidateCommand:@"moveUp" number:0]; }
- (void)moveDown:(id)s { [_reportTo appleCandidateCommand:@"moveDown" number:0]; }
- (void)pageUp:(id)s { [_reportTo appleCandidateCommand:@"pageUp" number:0]; }
- (void)pageDown:(id)s { [_reportTo appleCandidateCommand:@"pageDown" number:0]; }
- (void)selectCurrentlyFocusedItem { [_reportTo appleCandidateCommand:@"selectFocused" number:0]; }
- (NSUInteger)sortingBarSelectedIndex { return _hasSortingBar ? _sortingBarIndex : 0; }
- (BOOL)hasSortingBar { return _hasSortingBar; }
- (void)setExpanded:(BOOL)expanded {
    _expanded = expanded;
    if (expanded && !_hasSortingBar) { _hasSortingBar = YES; _sortingBarIndex = 0; }
}
- (void)selectSortingBarIndex:(NSUInteger)i { if (_hasSortingBar) _sortingBarIndex = i; }
- (void)reportSortingBarIndex:(NSUInteger)i {
    id mode = (_hasSortingBar && i < _sortingModes.count) ? _sortingModes[i] : nil;
    [_reportTo appleSelectSortingMode:mode];
}
- (void)storeSortingModes:(NSArray *)modes selected:(id)selected {
    _sortingModes = [modes isKindOfClass:NSArray.class] ? [modes copy] : nil;
    if (![selected respondsToSelector:@selector(length)] || [selected length] == 0) return;
    if (_selectedSortingMode == selected) return;
    _selectedSortingMode = selected;
    NSUInteger i = [_sortingModes indexOfObject:selected];
    if (i != NSNotFound) [self selectSortingBarIndex:i];
}
- (void)setSelectedSortingMode:(id)mode {
    if (_selectedSortingMode == mode) return;
    _selectedSortingMode = mode;
    NSUInteger i = mode ? [_sortingModes indexOfObject:mode] : NSNotFound;
    if (i == NSNotFound) return;
    [self selectSortingBarIndex:i];
    [self reportSortingBarIndex:i];
}
- (BOOL)windowIsExpandable { return [_reportTo appleWindowIsExpandable]; }
- (void)expand { if (_panelType != 1) self.expanded = YES; }
- (void)collapse {
    if (_panelType == 1) return;
    if (_expanded && self.sortingBarSelectedIndex != 0 && _sortingModes.count > 0) {
        [self selectSortingBarIndex:0];
        [self reportSortingBarIndex:0];
    }
    _expanded = NO;
}
- (void)windowWillAppear { [self selectSortingBarIndex:0]; }
- (void)verticalWindowWillShowList {
    if (_panelType != 1) return;
    if (_sortingModes.count > 1) {
        if (!_hasSortingBar) { _hasSortingBar = YES; _sortingBarIndex = 0; }
    } else {
        _hasSortingBar = NO;
        _sortingBarIndex = 0;
    }
}
- (void)clickSortingBarAtIndex:(NSUInteger)index {
    if (!_hasSortingBar) return;
    [self selectSortingBarIndex:index];
    [self reportSortingBarIndex:index];
}
- (void)replaceWithFreshPanel {
    _visible = NO;
    _expanded = NO;
    _focusedCandidate = nil;
    _sortingModes = nil;
    _selectedSortingMode = nil;
    _hasSortingBar = NO;
    _sortingBarIndex = 0;
}
- (BOOL)windowShouldAdjustToTotalCandidateSize { return _adjustsToTotalCandidateSize; }
- (void)setWindowShouldAdjustToTotalCandidateSize:(BOOL)b { _adjustsToTotalCandidateSize = b; }
- (void)selectNextSortingMethod {
    if ((!_expanded && _panelType != 1) || _sortingModes.count == 0) return;
    NSUInteger i = self.sortingBarSelectedIndex;
    NSUInteger next = (i + 1 >= _sortingModes.count) ? 0 : i + 1;
    [self selectSortingBarIndex:next];
    [self reportSortingBarIndex:next];
}
- (void)selectPreviousSortingMethod {
    if ((!_expanded && _panelType != 1) || _sortingModes.count == 0) return;
    NSUInteger i = self.sortingBarSelectedIndex;
    NSUInteger previous = (i == 0 ? _sortingModes.count - 1 : i - 1);
    [self selectSortingBarIndex:previous];
    [self reportSortingBarIndex:previous];
}
- (BOOL)numberKeyPressed:(NSUInteger)n { return [_reportTo appleCandidateCommand:@"number" number:(NSInteger)n]; }
- (NSMethodSignature *)methodSignatureForSelector:(SEL)s { return [super methodSignatureForSelector:s] ?: findSignature(s); }
- (void)forwardInvocation:(NSInvocation *)inv {
    [_reportTo appleAskedUnprepared:NSStringFromSelector(inv.selector) asked:@"選字視窗"];
    NSUInteger n = inv.methodSignature.methodReturnLength;
    if (n) { void *z = calloc(1, n); [inv setReturnValue:z]; free(z); }
}
@end

@interface ZFFakeController ()
@property (nonatomic, readwrite) ZFFakeDocument *client;
@property (nonatomic, readwrite) ZFFakeCandidatePanel *candidatePanel;
@property (nonatomic, readwrite, strong, nullable) id lastCandidateListDictionary;
@end

@implementation ZFFakeController
- (instancetype)init {
    if ((self = [super init])) {
        _client = [ZFFakeDocument new];
        _candidatePanel = [ZFFakeCandidatePanel new];
    }
    return self;
}
- (void)setDelegate:(id<ZFFakeDelegate>)d { _delegate = d; _candidatePanel.reportTo = d; _client.reportTo = d; }
- (id)candidateController { return _candidatePanel; }
- (BOOL)isIncrementalSearchInputContext { return _incrementalSearchContext; }
- (void)invalidateClientSideInfoCache {}
- (void)setMarkedText:(id)s selectionRange:(NSRange)sel replacementRange:(NSRange)rep {
    NSString *t = [s isKindOfClass:NSAttributedString.class] ? [s string] : (s ?: @"");
    [_client replaceWith:t selectionRange:sel stillComposing:YES];
    [_delegate appleSetMarkedText:t selectedRange:sel];
}
- (void)insertText:(id)s replacementRange:(NSRange)rep {
    NSString *t = [s isKindOfClass:NSAttributedString.class] ? [s string] : (s ?: @"");
    [_client replaceWith:t selectionRange:NSMakeRange(0, 0) stillComposing:NO];
    [_delegate appleInsertText:t];
}
- (void)showCandidateListDictionary:(id)d sortingModes:(id)m selectedSortingMode:(id)sm {
    NSArray *c = [d respondsToSelector:@selector(allCandidates)] ? [d performSelector:@selector(allCandidates)] : @[];
    BOOL wasVisible = _candidatePanel.visible;
    [_candidatePanel storeSortingModes:m selected:sm];
    [_candidatePanel verticalWindowWillShowList];
    if (!wasVisible) [_candidatePanel windowWillAppear];
    _lastCandidateListDictionary = d;
    [_delegate appleShowCandidates:c ?: @[]];
}
- (void)hideCandidates { if (_candidatePanel.visible) [_delegate appleHideCandidates]; }
- (void)didHideCandidates:(id)c {}
- (id)candidateControllerForTouchBar { return nil; }
- (id)candidateControllerForScrubber { return nil; }
- (id)makeTouchBarCandidateController { return nil; }
- (void)setCandidateControllerForTouchBar:(id)c {}
- (void)setCandidateController:(id)c {}
- (void)updateCandidateController:(id)c {}
- (BOOL)isVerticalLayout { return NO; }
- (NSUInteger)optionsForMenuController:(id)menuController { return _menuOptions; }
- (NSString *)selectedStringForMenuController:(id)menuController {
    if (_candidatePanel.visible) return nil;
    NSRange r = [_client selectedRange];
    if (r.location == NSNotFound || r.length == NSNotFound || r.length == 0) return nil;
    return [[_client attributedSubstringFromRange:r] string];
}
- (id)markForStyle:(NSInteger)style atRange:(NSRange)r { return @{}; }
- (NSMethodSignature *)methodSignatureForSelector:(SEL)s { return [super methodSignatureForSelector:s] ?: findSignature(s); }
- (void)forwardInvocation:(NSInvocation *)inv {
    [_delegate appleAskedUnprepared:NSStringFromSelector(inv.selector) asked:@"控制器"];
    NSUInteger n = inv.methodSignature.methodReturnLength;
    if (n) { void *z = calloc(1, n); [inv setReturnValue:z]; free(z); }
}
@end

@implementation ZFFakeDocument (caught)
- (NSMethodSignature *)methodSignatureForSelector:(SEL)s { return [super methodSignatureForSelector:s] ?: findSignature(s); }
- (void)forwardInvocation:(NSInvocation *)inv {
    [self.reportTo appleAskedUnprepared:NSStringFromSelector(inv.selector) asked:@"文件"];
    NSUInteger n = inv.methodSignature.methodReturnLength;
    if (n) { void *z = calloc(1, n); [inv setReturnValue:z]; free(z); }
}
@end

@implementation ZFAppleCandidateLayout

static id ZFSend(id o, const char *s) { return ((id (*)(id, SEL))objc_msgSend)(o, sel_getUid(s)); }
static id ZFSend1(id o, const char *s, id a) { return ((id (*)(id, SEL, id))objc_msgSend)(o, sel_getUid(s), a); }
static void ZFSet(id o, const char *s, id a) { ((void (*)(id, SEL, id))objc_msgSend)(o, sel_getUid(s), a); }
static void ZFSetDouble(id o, const char *s, double d) { ((void (*)(id, SEL, double))objc_msgSend)(o, sel_getUid(s), d); }
static void ZFSetUInt(id o, const char *s, NSUInteger u) { ((void (*)(id, SEL, NSUInteger))objc_msgSend)(o, sel_getUid(s), u); }
static void ZFCall(id o, const char *s) { ((void (*)(id, SEL))objc_msgSend)(o, sel_getUid(s)); }
static double ZFDouble(id o, const char *s) { return ((double (*)(id, SEL))objc_msgSend)(o, sel_getUid(s)); }
static BOOL ZFBool(id o, const char *s) { return ((BOOL (*)(id, SEL))objc_msgSend)(o, sel_getUid(s)); }
static CGSize ZFSize(id o, const char *s) { return ((CGSize (*)(id, SEL))objc_msgSend)(o, sel_getUid(s)); }
static CGPoint ZFPoint(id o, const char *s) { return ((CGPoint (*)(id, SEL))objc_msgSend)(o, sel_getUid(s)); }
static BOOL ZFResponds(id o, const char *s) { return o && [o respondsToSelector:sel_getUid(s)]; }
static BOOL ZFLacks(id o, const char *s) { return o && ![o respondsToSelector:sel_getUid(s)]; }
static NSString *ZFLacking(id o, const char *s) {
    return [NSString stringWithFormat:@"蘋果的選字視窗少了 %s 這個方法（%@，macOS 改過了），排不出來", s, NSStringFromClass([o class])];
}

static id ZFPrivatePart(id panel) {
    Class privateClass = objc_getClass("IMKCandidatesPrivate");
    if (!privateClass) return nil;
    for (Class k = object_getClass(panel); k; k = class_getSuperclass(k)) {
        unsigned n = 0;
        Ivar *ivars = class_copyIvarList(k, &n);
        for (unsigned i = 0; i < n; i++) {
            const char *type = ivar_getTypeEncoding(ivars[i]);
            if (!type || type[0] != '@') continue;
            id v = object_getIvar(panel, ivars[i]);
            if (v && [v isKindOfClass:privateClass]) { free(ivars); return v; }
        }
        free(ivars);
    }
    return nil;
}

static NSArray *ZFReadLine(id line, NSArray<NSNumber *> *groupStarts, NSString **missing) {
    if (ZFLacks(line, "candidateItems")) { *missing = ZFLacking(line, "candidateItems"); return nil; }
    NSMutableArray *cells = [NSMutableArray array];
    for (id item in ZFSend(line, "candidateItems")) {
        if (ZFLacks(item, "position") || ZFLacks(item, "size")) {
            *missing = ZFLacking(item, ZFLacks(item, "position") ? "position" : "size"); return nil;
        }
        NSIndexPath *path = ZFResponds(item, "indexPath") ? ZFSend(item, "indexPath") : nil;
        NSInteger index = -1;
        if (path.length >= 2 && [path indexAtPosition:0] < groupStarts.count)
            index = (NSInteger)(groupStarts[[path indexAtPosition:0]].unsignedIntegerValue + [path indexAtPosition:1]);
        [cells addObject:@{@"index": @(index), @"left": @(ZFPoint(item, "position").x), @"width": @(ZFSize(item, "size").width)}];
    }
    return cells;
}

+ (NSDictionary<NSString *, id> *)layoutListDictionary:(id)listDictionary
                                             fontSize:(CGFloat)fontSize
                                      titleAttributes:(NSDictionary *)titleAttributes
                                                error:(NSString **)error {
#define ZF_FAIL(msg) do { if (error) *error = (msg); return nil; } while (0)
#define ZF_NEED(obj, sel) do { if (ZFLacks((obj), (sel))) ZF_FAIL(ZFLacking((obj), (sel))); } while (0)
    if (!NSThread.isMainThread) ZF_FAIL(@"蘋果的選字視窗排版要在主執行緒上算");
    if (!listDictionary) ZF_FAIL(@"沒有候選字清單");
    dlopen("/System/Library/Frameworks/InputMethodKit.framework/InputMethodKit", RTLD_NOW);
    static id panel = nil;
    if (!panel) {
        Class panelClass = objc_getClass("CIMCandidateController") ?: objc_getClass("IMKCandidates");
        if (!panelClass) ZF_FAIL(@"這個系統沒有蘋果的選字視窗類別");
        if (![panelClass instancesRespondToSelector:sel_getUid("initWithServer:panelType:")])
            ZF_FAIL(([NSString stringWithFormat:@"蘋果的選字視窗少了 initWithServer:panelType: 這個方法（%@，macOS 改過了），排不出來",
                      NSStringFromClass(panelClass)]));
        panel = ((id (*)(id, SEL, id, NSUInteger))objc_msgSend)(ZFSend(panelClass, "alloc"),
                                                                 sel_getUid("initWithServer:panelType:"), nil, 2);
        if (!panel) ZF_FAIL(@"建不出蘋果的選字視窗物件");
    }
    if (fontSize <= 0) ZF_FAIL(@"還不知道候選字的字級");
    ZF_NEED(panel, "fontSize"); ZF_NEED(panel, "setFontSize:"); ZF_NEED(panel, "setTitleAttributes:");
    ZF_NEED(panel, "setAlignment:"); ZF_NEED(panel, "setPanelType:"); ZF_NEED(panel, "titleAttributes");
    ZF_NEED(panel, "setCandidateListDictionary:");
    if (ZFDouble(panel, "fontSize") != fontSize) { ZFSetDouble(panel, "setFontSize:", fontSize); ZFSet(panel, "setTitleAttributes:", nil); }
    ZFSetUInt(panel, "setAlignment:", 0);
    ZFSetUInt(panel, "setPanelType:", 2);
    if (titleAttributes) {
        ZFSet(panel, "setTitleAttributes:", titleAttributes);
    } else if (!ZFSend(panel, "titleAttributes")) {
        CTFontRef font = CTFontCreateUIFontForLanguage(kCTFontUIFontSystem, fontSize, CFSTR("zh-Hant"));
        if (font) { ZFSet(panel, "setTitleAttributes:", @{NSFontAttributeName: (__bridge id)font}); CFRelease(font); }
    }
    id privatePart = ZFPrivatePart(panel);
    ZF_NEED(privatePart, "candidateWindowController"); ZF_NEED(privatePart, "candidateListDictionary");
    id controller = privatePart ? ZFSend(privatePart, "candidateWindowController") : nil;
    if (!controller) ZF_FAIL(@"找不到蘋果選字視窗裡面的控制器");
    if (!ZFResponds(controller, "oneLineLayout") || !ZFResponds(controller, "multiLineLayout") || !ZFResponds(controller, "isOneLine"))
        ZF_FAIL(([NSString stringWithFormat:@"蘋果的選字視窗控制器是 %@，不是會展開的那一種", NSStringFromClass([controller class])]));
    ZF_NEED(controller, "setCandidateGroups:"); ZF_NEED(controller, "setSelectedSortingMode:");
    ZF_NEED(controller, "willShowCandidates"); ZF_NEED(controller, "updateLayoutTraits"); ZF_NEED(controller, "updateLayout");
    ZF_NEED(controller, "lineLayout");

    @try {
        ZFSet(panel, "setCandidateListDictionary:", listDictionary);
        id handedOver = ZFSend(privatePart, "candidateListDictionary");
        ZFSet(controller, "setCandidateGroups:", handedOver);
        ZFSet(controller, "setSelectedSortingMode:", nil);
        ZFCall(controller, "willShowCandidates");
        ZFCall(controller, "updateLayoutTraits");
        ZFCall(controller, "updateLayout");

        NSMutableArray<NSNumber *> *groupStarts = [NSMutableArray array];
        NSMutableArray *all = [NSMutableArray array];
        id rawOrderedKeys = ZFResponds(handedOver, "orderedKeys") ? ZFSend(handedOver, "orderedKeys") : nil;
        NSArray *orderedKeys = [rawOrderedKeys isKindOfClass:NSArray.class] ? rawOrderedKeys : @[];
        for (id key in orderedKeys) {
            ZF_NEED(handedOver, "candidateListForKey:");
            [groupStarts addObject:@(all.count)];
            id list = ZFSend1(handedOver, "candidateListForKey:", key);
            id rawCands = ZFResponds(list, "candidates") ? ZFSend(list, "candidates") : nil;
            if ([rawCands isKindOfClass:NSArray.class]) [all addObjectsFromArray:rawCands];
        }
        NSMutableSet *seen = [NSMutableSet set];
        NSUInteger duplicates = 0;
        for (id c in all) {
            NSString *identifier = ZFResponds(c, "stringIdentifier") ? ZFSend(c, "stringIdentifier") : @"";
            NSString *key = [identifier isKindOfClass:NSString.class] ? identifier : @"";
            if ([seen containsObject:key]) duplicates++; else [seen addObject:key];
        }
        id lineLayout = ZFSend(controller, "lineLayout");
        ZF_NEED(lineLayout, "entries");
        id rawCollapsed = lineLayout ? ZFSend(lineLayout, "entries") : nil;
        NSArray *collapsedLines = [rawCollapsed isKindOfClass:NSArray.class] ? rawCollapsed : @[];
        NSString *missing = nil;
        NSArray *firstLine = collapsedLines.count ? ZFReadLine(collapsedLines[0], groupStarts, &missing) : @[];
        if (missing || !firstLine) ZF_FAIL(missing ?: @"選字視窗讀不出第一列");
        NSMutableArray *collapsed = [NSMutableArray array];
        for (id line in collapsedLines) {
            NSArray *cells = ZFReadLine(line, groupStarts, &missing);
            if (missing || !cells) ZF_FAIL(missing ?: @"選字視窗讀不出候選列");
            [collapsed addObject:cells];
        }
        BOOL oneLine = ZFBool(controller, "isOneLine");
        NSMutableArray *grid = [NSMutableArray array];
        id multiLine = ZFSend(controller, "multiLineLayout");
        ZF_NEED(multiLine, "entries");
        id rawGrid = multiLine ? ZFSend(multiLine, "entries") : nil;
        NSArray *gridEntries = [rawGrid isKindOfClass:NSArray.class] ? rawGrid : @[];
        for (id line in gridEntries) {
            NSArray *cells = ZFReadLine(line, groupStarts, &missing);
            if (missing || !cells) ZF_FAIL(missing ?: @"選字視窗讀不出展開候選列");
            [grid addObject:cells];
        }
        return @{@"collapsedFirstLine": firstLine, @"collapsedLines": collapsed, @"isOneLine": @(oneLine), @"gridLines": grid,
                 @"candidateCount": @(all.count), @"duplicateIdentifiers": @(duplicates)};
    } @catch (NSException *exception) {
        ZF_FAIL(([NSString stringWithFormat:@"蘋果選字視窗排版發生例外：%@", exception.reason ?: exception.name ?: @"NSException"]));
    }
#undef ZF_NEED
#undef ZF_FAIL
}

@end

BOOL ZFPerformCatchingException(void (NS_NOESCAPE ^block)(void), NSString * _Nullable * _Nullable caughtException) {
    @try {
        block();
        return YES;
    } @catch (NSException *exception) {
        if (caughtException) {
            NSString *name = exception.name ?: @"NSException";
            NSString *reason = exception.reason ?: @"";
            *caughtException = reason.length > 0 ? [NSString stringWithFormat:@"%@: %@", name, reason] : name;
        }
        return NO;
    }
}
