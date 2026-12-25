#import <AppKit/AppKit.h>

extern NSString *PocketCache(void);
extern NSData *PocketTool(NSString *name, NSArray<NSString *> *arguments,
                          NSString *input, NSError **error);

@interface Media : NSView
@property (copy) void (^action)(NSString *name, NSString *arg);
- (void)play:(NSDictionary *)track;
- (void)stop;
- (void)toggle;
- (void)cover:(NSString *)key into:(NSImageView *)view;
- (void)reset;
@end
