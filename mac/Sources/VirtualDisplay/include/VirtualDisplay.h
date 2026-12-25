#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// A display that only exists while this object does. macOS removes it when the process ends, however that happens.
@interface VirtualDisplay : NSObject
/// False if this macOS no longer has the private classes behind it, or has changed them.
@property(class, readonly) BOOL isPossible;
@property(readonly) CGDirectDisplayID displayID;
/// In points, of which each has four pixels.
- (nullable instancetype)initWithName:(NSString *)name width:(uint32_t)width height:(uint32_t)height NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;
@end

NS_ASSUME_NONNULL_END
