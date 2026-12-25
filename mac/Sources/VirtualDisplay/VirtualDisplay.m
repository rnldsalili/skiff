#import "VirtualDisplay.h"

// Apple has no public way to do this. These are only looked up by name, so nothing here depends on them being there.
@protocol PrivateMode
- (instancetype)initWithWidth:(uint32_t)width height:(uint32_t)height refreshRate:(double)rate;
@end
@protocol PrivateSettings
@property uint32_t hiDPI;
@property(strong) NSArray *modes;
@end
@protocol PrivateDescriptor
@property uint32_t vendorID, productID, serialNumber, maxPixelsWide, maxPixelsHigh;
@property(strong) NSString *name;
@property CGSize sizeInMillimeters;
@property CGPoint redPrimary, greenPrimary, bluePrimary, whitePoint;
@property(strong) dispatch_queue_t queue;
@end
@protocol PrivateDisplay
@property(readonly) uint32_t displayID;
- (instancetype)initWithDescriptor:(id)descriptor;
- (BOOL)applySettings:(id)settings;
@end

static Class Find(NSString *name, NSArray<NSString *> *selectors) {
  Class found = NSClassFromString(name);
  for (NSString *selector in selectors) if (![found instancesRespondToSelector:NSSelectorFromString(selector)]) return nil;
  return found;
}
static Class Mode(void) { return Find(@"CGVirtualDisplayMode", @[@"initWithWidth:height:refreshRate:"]); }
static Class Settings(void) { return Find(@"CGVirtualDisplaySettings", @[@"setHiDPI:", @"setModes:"]); }
static Class Display(void) { return Find(@"CGVirtualDisplay", @[@"initWithDescriptor:", @"applySettings:", @"displayID"]); }
static Class Descriptor(void) {
  return Find(@"CGVirtualDisplayDescriptor", @[
    @"setVendorID:", @"setProductID:", @"setSerialNumber:", @"setMaxPixelsWide:", @"setMaxPixelsHigh:", @"setName:", @"setSizeInMillimeters:",
    @"setRedPrimary:", @"setGreenPrimary:", @"setBluePrimary:", @"setWhitePoint:", @"setQueue:",
  ]);
}

@implementation VirtualDisplay {
  id<PrivateDisplay> _display;
}

+ (BOOL)isPossible { return Mode() && Settings() && Descriptor() && Display(); }

- (nullable instancetype)initWithName:(NSString *)name width:(uint32_t)width height:(uint32_t)height {
  if (!(self = [super init]) || !VirtualDisplay.isPossible) return nil;
  @try {
    id<PrivateDescriptor> descriptor = [[Descriptor() alloc] init];
    descriptor.name = name;
    descriptor.vendorID = 0x536b; descriptor.productID = 0x6967;
    descriptor.serialNumber = width << 16 | height; // macOS remembers settings by this, and those for another size would not fit
    descriptor.maxPixelsWide = width * 2; descriptor.maxPixelsHigh = height * 2;
    descriptor.sizeInMillimeters = CGSizeMake(width * 25.4 / 110, height * 25.4 / 110);
    descriptor.redPrimary = CGPointMake(0.64, 0.33); descriptor.greenPrimary = CGPointMake(0.3, 0.6); // sRGB, as the picture is sent
    descriptor.bluePrimary = CGPointMake(0.15, 0.06); descriptor.whitePoint = CGPointMake(0.3127, 0.329);
    descriptor.queue = dispatch_queue_create("app.skiff.display", DISPATCH_QUEUE_SERIAL);
    id<PrivateSettings> settings = [[Settings() alloc] init];
    settings.hiDPI = 1;
    settings.modes = @[[[Mode() alloc] initWithWidth:width height:height refreshRate:60]];
    _display = [[Display() alloc] initWithDescriptor:descriptor];
    if (!_display.displayID || ![_display applySettings:settings]) return nil;
  } @catch (NSException *problem) {
    NSLog(@"Skiff: no virtual display: %@", problem);
    return nil;
  }
  return self;
}

- (CGDirectDisplayID)displayID { return _display.displayID; }

@end
