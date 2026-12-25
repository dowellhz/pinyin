#import <Foundation/Foundation.h>

BOOL QingPinInInputMethods(NSURL *app);
BOOL CopyQingPin(NSURL *source, NSURL *folder, BOOL replace, NSURL **backup, NSError **error);
// Removes the browser's download flag from every item in an app bundle.
BOOL ClearQuarantine(NSURL *app);
// Quits other processes with this bundle ID, forcing any that remain after the
// timeout. Returns NO if one is still running.
BOOL StopRunningApps(NSString *bundleID, NSTimeInterval timeout);
int RunQingPinInstaller(NSURL *source);
