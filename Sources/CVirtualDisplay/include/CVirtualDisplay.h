#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>

// Private CoreGraphics API (the same one Sidecar / Luna Display / DeskPad use).
// The classes live in CoreGraphics.framework; we only declare them here.

@interface CGVirtualDisplayMode : NSObject
@property(readonly, nonatomic) unsigned int width;
@property(readonly, nonatomic) unsigned int height;
@property(readonly, nonatomic) double refreshRate;
- (nonnull instancetype)initWithWidth:(unsigned int)width
                               height:(unsigned int)height
                          refreshRate:(double)refreshRate;
@end

@interface CGVirtualDisplaySettings : NSObject
@property(nonatomic) unsigned int hiDPI;
@property(retain, nonatomic, nullable) NSArray<CGVirtualDisplayMode *> *modes;
- (nonnull instancetype)init;
@end

@interface CGVirtualDisplayDescriptor : NSObject
@property(retain, nonatomic, nullable) dispatch_queue_t queue;
@property(retain, nonatomic, nullable) NSString *name;
@property(nonatomic) unsigned int maxPixelsWide;
@property(nonatomic) unsigned int maxPixelsHigh;
@property(nonatomic) CGSize sizeInMillimeters;
@property(nonatomic) unsigned int productID;
@property(nonatomic) unsigned int vendorID;
@property(nonatomic) unsigned int serialNum;
- (nonnull instancetype)init;
@end

@interface CGVirtualDisplay : NSObject
@property(readonly, nonatomic) unsigned int displayID;
- (nullable instancetype)initWithDescriptor:(nonnull CGVirtualDisplayDescriptor *)descriptor;
- (BOOL)applySettings:(nonnull CGVirtualDisplaySettings *)settings;
@end
