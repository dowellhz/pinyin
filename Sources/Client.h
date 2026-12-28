#import <InputMethodKit/InputMethodKit.h>
#import "Session.h"

typedef NS_ENUM(NSUInteger, QPMarkReconcileState) {
    QPMarkReconcileIntact = 0,
    QPMarkReconcileGone,
    QPMarkReconcileUnknown,
    QPMarkReconcileAborted
};

// The client owns its document. Only touch the current marked range.
@interface Session (Client)
- (BOOL)clearIfSecure:(BOOL)secure inClient:(id<IMKTextInput>)client;
- (QPMarkReconcileState)reconcileDeferredMarkInClient:(id<IMKTextInput>)client hasOrphanHostMark:(BOOL *)outOrphanMark;
- (void)retractOrphanMarkInClient:(id<IMKTextInput>)client;
- (BOOL)queryCaretRect:(NSRect *)outRect inClient:(id<IMKTextInput>)client;
- (void)prepareContextIn:(id<IMKTextInput>)client;
- (BOOL)deliverTo:(id<IMKTextInput>)client;
- (void)finishIn:(id<IMKTextInput>)client;
- (void)finishIn:(id<IMKTextInput>)client secure:(BOOL)secure;
- (void)finishIn:(id<IMKTextInput>)client secure:(BOOL)secure verifyMark:(BOOL)verifyMark;
@end
