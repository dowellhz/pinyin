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

// Positive document identity confirmation: requires both snapshots to carry equal non-nil UUIDs.
// Two nil identifiers mean the host omitted identity and NEVER positively prove the same field.
static inline BOOL QPProxyDocumentConfirmedSame(NSUUID * _Nullable aDoc, NSUUID * _Nullable bDoc) {
    return aDoc != nil && bDoc != nil && [aDoc isEqual:bDoc];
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

typedef NS_ENUM(NSUInteger, QPProxySecureStatus) {
    QPProxySecureConfirmedNonSecure = 0, // Selector present, did not throw, explicitly returned NO
    QPProxySecureConfirmedSecure,        // Selector present, did not throw, explicitly returned YES
    QPProxySecureUnknown                 // Proxy nil, selector missing, or getter threw NSException
};

typedef struct {
    BOOL ok;
    BOOL docOK;
    BOOL docSwitched;
    QPProxySecureStatus secureStatus;
} QPProxyContextReadStatus;

static inline QPProxySecureStatus QPQueryProxySecureStatus(id<UITextDocumentProxy> _Nullable proxy) {
    if (!proxy || ![proxy respondsToSelector:@selector(isSecureTextEntry)]) {
        return QPProxySecureUnknown;
    }
    @try {
        return proxy.secureTextEntry ? QPProxySecureConfirmedSecure : QPProxySecureConfirmedNonSecure;
    } @catch (NSException *e) {
        (void)e;
        return QPProxySecureUnknown;
    }
}

// Step-verified text/selection presence probe: checks ConfirmedNonSecure before querying `hasText`,
// and re-verifies `documentIdentifier` continuity and ConfirmedNonSecure status right after `hasText`
// so `selectedText` is NEVER read if `hasText` already returned YES, threw, switched targets, or turned secure.
static inline QPProxyContextReadStatus
QPProxyReadVerifiedHasTextOrSelection(id<UITextDocumentProxy> _Nullable proxy,
                                      NSUUID * _Nullable expectedDoc,
                                      BOOL requireExpectedDocMatch,
                                      BOOL * _Nullable outHasAny,
                                      NSUUID * _Nullable __autoreleasing * _Nullable outObservedDoc) {
    if (outHasAny) *outHasAny = NO;
    if (outObservedDoc) *outObservedDoc = nil;
    QPProxyContextReadStatus st = { NO, NO, NO, QPProxySecureUnknown };
    if (!proxy) return st;

    st.secureStatus = QPQueryProxySecureStatus(proxy);
    if (st.secureStatus != QPProxySecureConfirmedNonSecure) {
        NSUUID *curDoc = nil;
        st.docOK = QPQueryProxyDocumentID(proxy, &curDoc);
        if (outObservedDoc) *outObservedDoc = curDoc;
        if (st.docOK && (requireExpectedDocMatch || expectedDoc != nil)) {
            st.docSwitched = QPProxyDocumentSwitched(expectedDoc, curDoc);
        }
        return st;
    }

    BOOL has = NO;
    BOOL step1OK = NO;
    @try {
        has = proxy.hasText;
        step1OK = YES;
    } @catch (NSException *e) {
        (void)e;
    }
    NSUUID *midDoc = nil;
    st.docOK = QPQueryProxyDocumentID(proxy, &midDoc);
    if (outObservedDoc) *outObservedDoc = midDoc;
    if (st.docOK && (requireExpectedDocMatch || expectedDoc != nil)) {
        st.docSwitched = QPProxyDocumentSwitched(expectedDoc, midDoc);
    }
    st.secureStatus = QPQueryProxySecureStatus(proxy);
    if (!step1OK || !st.docOK || st.docSwitched || st.secureStatus != QPProxySecureConfirmedNonSecure) {
        return st;
    }
    if (has) {
        if (outHasAny) *outHasAny = YES;
        st.ok = YES;
        return st;
    }

    BOOL hasSel = NO;
    BOOL step2OK = NO;
    @try {
        hasSel = (proxy.selectedText.length > 0);
        step2OK = YES;
    } @catch (NSException *e) {
        (void)e;
    }
    NSUUID *endDoc = nil;
    st.docOK = QPQueryProxyDocumentID(proxy, &endDoc);
    if (outObservedDoc) *outObservedDoc = endDoc;
    if (st.docOK && (requireExpectedDocMatch || expectedDoc != nil)) {
        st.docSwitched = QPProxyDocumentSwitched(expectedDoc, endDoc);
    }
    st.secureStatus = QPQueryProxySecureStatus(proxy);
    if (!step2OK || !st.docOK || st.docSwitched || st.secureStatus != QPProxySecureConfirmedNonSecure) {
        return st;
    }
    if (outHasAny) *outHasAny = hasSel;
    st.ok = YES;
    return st;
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

// Step-verified context read transaction: re-verifies documentIdentifier continuity and
// ConfirmedNonSecure status after EVERY individual XPC getter so a mid-read target switch or
// secureTextEntry transition during `documentContextBeforeInput` immediately halts without
// ever invoking `documentContextAfterInput` or `hasText`/`selectedText` on the new/secure target.
static inline QPProxyContextReadStatus
QPProxyReadVerifiedSurroundingContext(id<UITextDocumentProxy> _Nullable proxy,
                                      NSUUID * _Nullable expectedDoc,
                                      BOOL requireExpectedDocMatch,
                                      NSString * _Nullable __autoreleasing * _Nullable outBefore,
                                      NSString * _Nullable __autoreleasing * _Nullable outAfter,
                                      BOOL * _Nullable outHasTextOrSelection,
                                      NSUUID * _Nullable __autoreleasing * _Nullable outObservedDoc) {
    if (outBefore) *outBefore = @"";
    if (outAfter) *outAfter = @"";
    if (outHasTextOrSelection) *outHasTextOrSelection = NO;
    if (outObservedDoc) *outObservedDoc = nil;
    QPProxyContextReadStatus st = { NO, NO, NO, QPProxySecureUnknown };
    if (!proxy) return st;

    st.secureStatus = QPQueryProxySecureStatus(proxy);
    if (st.secureStatus != QPProxySecureConfirmedNonSecure) {
        NSUUID *curDoc = nil;
        st.docOK = QPQueryProxyDocumentID(proxy, &curDoc);
        if (outObservedDoc) *outObservedDoc = curDoc;
        if (st.docOK && (requireExpectedDocMatch || expectedDoc != nil)) {
            st.docSwitched = QPProxyDocumentSwitched(expectedDoc, curDoc);
        }
        return st;
    }

    NSString *before = @"";
    BOOL step1OK = NO;
    @try {
        before = proxy.documentContextBeforeInput ?: @"";
        step1OK = YES;
    } @catch (NSException *e) {
        (void)e;
    }
    NSUUID *midDoc = nil;
    st.docOK = QPQueryProxyDocumentID(proxy, &midDoc);
    if (outObservedDoc) *outObservedDoc = midDoc;
    if (st.docOK && (requireExpectedDocMatch || expectedDoc != nil)) {
        st.docSwitched = QPProxyDocumentSwitched(expectedDoc, midDoc);
    }
    st.secureStatus = QPQueryProxySecureStatus(proxy);
    if (!step1OK || !st.docOK || st.docSwitched || st.secureStatus != QPProxySecureConfirmedNonSecure) {
        return st;
    }

    NSString *after = @"";
    BOOL step2OK = NO;
    @try {
        after = proxy.documentContextAfterInput ?: @"";
        step2OK = YES;
    } @catch (NSException *e) {
        (void)e;
    }
    NSUUID *afterDoc = nil;
    st.docOK = QPQueryProxyDocumentID(proxy, &afterDoc);
    if (outObservedDoc) *outObservedDoc = afterDoc;
    if (st.docOK && (requireExpectedDocMatch || expectedDoc != nil)) {
        st.docSwitched = QPProxyDocumentSwitched(expectedDoc, afterDoc);
    }
    st.secureStatus = QPQueryProxySecureStatus(proxy);
    if (!step2OK || !st.docOK || st.docSwitched || st.secureStatus != QPProxySecureConfirmedNonSecure) {
        return st;
    }

    BOOL hasAny = NO;
    if (outHasTextOrSelection) {
        QPProxyContextReadStatus presSt = QPProxyReadVerifiedHasTextOrSelection(proxy,
                                                                                expectedDoc,
                                                                                requireExpectedDocMatch,
                                                                                &hasAny,
                                                                                outObservedDoc);
        st.docOK = presSt.docOK;
        st.docSwitched = presSt.docSwitched;
        st.secureStatus = presSt.secureStatus;
        if (!presSt.ok) {
            return st;
        }
    }

    if (outBefore) *outBefore = before;
    if (outAfter) *outAfter = after;
    if (outHasTextOrSelection) *outHasTextOrSelection = hasAny;
    st.ok = YES;
    return st;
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
