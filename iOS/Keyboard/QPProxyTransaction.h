#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

// Exception-safe, zero-cache UITextDocumentProxy I/O primitives.
// Every synchronous proxy RPC can cross an asynchronous host field switch or secureTextEntry transition,
// so security and document identity must always be queried live rather than cached across RPCs.

static inline BOOL QPQueryProxyDocumentID(id<UITextDocumentProxy> _Nullable proxy,
                                          NSUUID * _Nullable __autoreleasing * _Nullable outDocID) {
    if (outDocID) *outDocID = nil;
    if (!proxy || ![proxy respondsToSelector:@selector(documentIdentifier)]) return NO;
    @try {
        NSUUID *doc = proxy.documentIdentifier;
        if (outDocID) *outDocID = doc;
        return YES;
    } @catch (NSException *e) {
        (void)e;
        return NO;
    }
}

static inline NSUUID * _Nullable QPProxyDocumentID(id<UITextDocumentProxy> _Nullable proxy) {
    NSUUID *doc = nil;
    QPQueryProxyDocumentID(proxy, &doc);
    return doc;
}

static inline BOOL QPProxyDocumentSwitched(NSUUID * _Nullable beforeDoc, NSUUID * _Nullable afterDoc) {
    if (beforeDoc == nil && afterDoc == nil) return NO;
    if (beforeDoc == nil || afterDoc == nil) return YES;
    return ![beforeDoc isEqual:afterDoc];
}

static inline BOOL QPProxyDocumentChangedOrLost(NSUUID * _Nullable beforeDoc,
                                                BOOL afterOK,
                                                NSUUID * _Nullable afterDoc) {
    return !afterOK || QPProxyDocumentSwitched(beforeDoc, afterDoc);
}

static inline BOOL QPQueryProxySecure(id<UITextDocumentProxy> _Nullable proxy, BOOL * _Nullable outSecure) {
    if (outSecure) *outSecure = NO;
    if (!proxy) return NO;
    if (![proxy respondsToSelector:@selector(isSecureTextEntry)]) return YES;
    @try {
        BOOL sec = proxy.secureTextEntry;
        if (outSecure) *outSecure = sec;
        return YES;
    } @catch (NSException *e) {
        (void)e;
        return NO;
    }
}

static inline BOOL QPProxyReadHasTextOrSelection(id<UITextDocumentProxy> _Nullable proxy,
                                                 BOOL * _Nullable outHasAny) {
    if (outHasAny) *outHasAny = NO;
    if (!proxy) return NO;
    @try {
        BOOL has = proxy.hasText || proxy.selectedText.length > 0;
        if (outHasAny) *outHasAny = has;
        return YES;
    } @catch (NSException *e) {
        (void)e;
        return NO;
    }
}

static inline BOOL QPProxyReadBeforeContext(id<UITextDocumentProxy> _Nullable proxy,
                                            NSString * _Nullable __autoreleasing * _Nullable outBefore) {
    if (outBefore) *outBefore = @"";
    if (!proxy) return NO;
    @try {
        NSString *before = proxy.documentContextBeforeInput ?: @"";
        if (outBefore) *outBefore = before;
        return YES;
    } @catch (NSException *e) {
        (void)e;
        return NO;
    }
}

static inline BOOL QPProxyReadSurroundingContext(id<UITextDocumentProxy> _Nullable proxy,
                                                 NSString * _Nullable __autoreleasing * _Nullable outBefore,
                                                 NSString * _Nullable __autoreleasing * _Nullable outAfter,
                                                 BOOL * _Nullable outHasTextOrSelection) {
    if (outBefore) *outBefore = @"";
    if (outAfter) *outAfter = @"";
    if (outHasTextOrSelection) *outHasTextOrSelection = NO;
    if (!proxy) return NO;
    @try {
        NSString *before = proxy.documentContextBeforeInput ?: @"";
        NSString *after = proxy.documentContextAfterInput ?: @"";
        if (outHasTextOrSelection) {
            *outHasTextOrSelection = proxy.hasText || proxy.selectedText.length > 0;
        }
        if (outBefore) *outBefore = before;
        if (outAfter) *outAfter = after;
        return YES;
    } @catch (NSException *e) {
        (void)e;
        return NO;
    }
}

static inline BOOL QPProxyPerformWrite(id<UITextDocumentProxy> _Nullable proxy,
                                       void (NS_NOESCAPE ^block)(void)) {
    if (!proxy || !block) return NO;
    @try {
        block();
        return YES;
    } @catch (NSException *e) {
        (void)e;
        return NO;
    }
}

NS_ASSUME_NONNULL_END
