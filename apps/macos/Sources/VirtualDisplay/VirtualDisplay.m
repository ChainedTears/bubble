#import "VirtualDisplay.h"

// Looked up by name, so the app still launches if they are ever removed.
CGVirtualDisplay *BubbleCreateDisplay(NSString *name, unsigned int maxWidth, unsigned int maxHeight) {
    Class descriptorClass = NSClassFromString(@"CGVirtualDisplayDescriptor"), displayClass = NSClassFromString(@"CGVirtualDisplay");
    if (!descriptorClass || !displayClass) return nil;
    CGVirtualDisplayDescriptor *d = [descriptorClass new];
    d.name = name;
    d.vendorID = 0xB0BB;
    d.productID = 1;
    d.serialNum = 1;
    d.maxPixelsWide = maxWidth;
    d.maxPixelsHigh = maxHeight;
    d.sizeInMillimeters = CGSizeMake(160, 230);
    d.redPrimary = CGPointMake(0.680, 0.320); // Display P3
    d.greenPrimary = CGPointMake(0.265, 0.690);
    d.bluePrimary = CGPointMake(0.150, 0.060);
    d.whitePoint = CGPointMake(0.3127, 0.3290);
    d.queue = dispatch_get_main_queue();
    return [(CGVirtualDisplay *)[displayClass alloc] initWithDescriptor:d];
}

BOOL BubbleSetDisplayMode(CGVirtualDisplay *display, unsigned int width, unsigned int height, BOOL hiDPI, double rate) {
    Class settingsClass = NSClassFromString(@"CGVirtualDisplaySettings"), modeClass = NSClassFromString(@"CGVirtualDisplayMode");
    if (!settingsClass || !modeClass) return NO;
    CGVirtualDisplaySettings *s = [settingsClass new];
    s.hiDPI = hiDPI ? 1 : 0;
    s.modes = @[ [(CGVirtualDisplayMode *)[modeClass alloc] initWithWidth:width height:height refreshRate:rate] ];
    return [display applySettings:s];
}
