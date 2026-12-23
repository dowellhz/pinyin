#import <Foundation/Foundation.h>

BOOL QingPinInInputMethods(NSURL *app);
BOOL CopyQingPin(NSURL *source, NSURL *folder, BOOL replace, NSURL **backup, NSError **error);
int RunQingPinInstaller(NSURL *source);
