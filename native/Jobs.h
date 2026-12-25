#import <Foundation/Foundation.h>
NSString *PocketCache(void);
NSString *PocketSupport(void);
void PocketEndSession(void);
BOOL PocketAuthorizeSession(NSError **error);
NSData *PocketTool(NSString *name, NSArray<NSString *> *args, NSString *input, NSError **error);
NSData *PocketPlex(NSArray<NSString *> *args, NSString *input, void (^progress)(NSString *), NSError **error);
NSData *PocketPage(NSArray<NSString *> *args, NSProgress *request, NSError **error);
NSString *PocketPagePath(NSArray *args, NSString *library);
id PocketJSON(NSData *data);
NSData *PocketData(id value);
NSDictionary *PocketInspect(NSString *mount, NSError **error);
BOOL PocketSync(NSDictionary *plan, void (^status)(NSString *), NSError **error);
BOOL PocketTransfer(NSDictionary *plan, NSProgress *progress, void (^status)(NSString *), NSError **error);
NSArray *PocketDevices(void);
BOOL PocketPending(NSString *mount);
