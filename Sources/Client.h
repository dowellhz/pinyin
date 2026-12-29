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
- (QPMarkReconcileState)reconcileDeferredMarkInClient:(id<IMKTextInput>)client
                                    hasOrphanHostMark:(BOOL *)outOrphanMark
                                   hasForeignHostMark:(BOOL *)outForeignMark
                                     foreignMarkRange:(NSRange *)outForeignRange
                                     foreignDocLength:(NSUInteger *)outForeignDocLength
                                hasUnverifiedHostMark:(BOOL *)outUnverifiedMark;
- (QPMarkReconcileState)reconcileUnresolvedMarkInClient:(id<IMKTextInput>)client
                                      hasOrphanHostMark:(BOOL *)outOrphanMark
                                     hasForeignHostMark:(BOOL *)outForeignMark
                                       foreignMarkRange:(NSRange *)outForeignRange
                                       foreignDocLength:(NSUInteger *)outForeignDocLength
                                  hasUnverifiedHostMark:(BOOL *)outUnverifiedMark;
- (QPMarkReconcileState)inspectForeignHostMarkInClient:(id<IMKTextInput>)client
                                             lastRange:(NSRange *)ioRange
                                         lastDocLength:(NSUInteger *)ioDocLength
                                      reenteredSession:(BOOL)reenteredSession;
- (BOOL)retractOrphanMarkInClient:(id<IMKTextInput>)client;
- (BOOL)queryCaretRect:(NSRect *)outRect inClient:(id<IMKTextInput>)client;
- (void)prepareContextIn:(id<IMKTextInput>)client;
- (BOOL)deliverTo:(id<IMKTextInput>)client;
- (void)finishIn:(id<IMKTextInput>)client;
- (void)finishIn:(id<IMKTextInput>)client secure:(BOOL)secure;
- (void)finishIn:(id<IMKTextInput>)client secure:(BOOL)secure verifyMark:(BOOL)verifyMark;
@end
