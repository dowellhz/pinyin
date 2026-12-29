#import <InputMethodKit/InputMethodKit.h>
#import "Session.h"

#ifdef QINGPIN_TESTING
extern BOOL (*QPTestSecureInputHook)(void);
#endif

BOOL QPIsSecureInputActive(void);

typedef NS_ENUM(NSUInteger, QPMarkReconcileState) {
    QPMarkReconcileIntact = 0,
    QPMarkReconcileGone,
    QPMarkReconcileUnknown,
    QPMarkReconcileAborted
};

typedef struct {
    QPMarkReconcileState state;
    BOOL orphanHostMark;
    BOOL foreignHostMark;
    BOOL unverifiedHostMark;
} QPMarkReconcileResult;

// The client owns its document. Only touch the current marked range.
@interface Session (Client)
- (BOOL)clearIfSecure:(BOOL)secure inClient:(id<IMKTextInput>)client;
- (QPMarkReconcileResult)reconcileDeferredMarkInClient:(id<IMKTextInput>)client;
- (QPMarkReconcileResult)reconcileUnresolvedMarkInClient:(id<IMKTextInput>)client;
- (QPMarkReconcileState)inspectForeignHostMarkInClient:(id<IMKTextInput>)client;
- (BOOL)retractOrphanMarkInClient:(id<IMKTextInput>)client;
- (BOOL)queryCaretRect:(NSRect *)outRect inClient:(id<IMKTextInput>)client;
- (void)prepareContextIn:(id<IMKTextInput>)client;
- (BOOL)deliverTo:(id<IMKTextInput>)client;
- (void)finishIn:(id<IMKTextInput>)client;
- (void)finishIn:(id<IMKTextInput>)client secure:(BOOL)secure;
- (void)finishIn:(id<IMKTextInput>)client secure:(BOOL)secure verifyMark:(BOOL)verifyMark;
@end
