#import <Foundation/Foundation.h>

// One serial user of the USB controls for the lifetime of a slider gesture.
@interface ONELevelSession : NSObject
+ (nullable instancetype)open;
- (nonnull instancetype)init NS_UNAVAILABLE;
- (BOOL)setOutputDb:(double)db;
- (BOOL)setGainDb:(double)db forPin:(uint8_t)pin;
- (BOOL)setMonitorDb:(double)db forPin:(uint8_t)pin;
@end
