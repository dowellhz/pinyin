#import "Controller.h"

@interface QPSettings : NSWindowController
- (instancetype)initWithModes:(InputModes *)modes engine:(Engine *)engine learning:(LearnedWords *)learning
                    shortcuts:(QuickText *)shortcuts vocabulary:(NSURL *)vocabulary;
- (void)presentFrom:(QingInputController *)controller;
- (void)addText:(NSString *)text abbreviation:(NSString *)code asPhrase:(BOOL)phrase
           from:(QingInputController *)controller;
@end
