#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>

@interface NSObject (CGVirtualDisplayPrivate)
- (void)setQueue:(dispatch_queue_t)queue;
- (void)setName:(NSString *)name;
- (void)setSizeInMillimeters:(CGSize)size;
- (void)setVendorID:(unsigned int)vendorID;
- (void)setProductID:(unsigned int)productID;
- (void)setSerialNum:(unsigned int)serialNum;
- (void)setWhitePoint:(CGPoint)p;
- (void)setRedPrimary:(CGPoint)p;
- (void)setGreenPrimary:(CGPoint)p;
- (void)setBluePrimary:(CGPoint)p;
- (void)setMaxPixelsWide:(unsigned int)w;
- (void)setMaxPixelsHigh:(unsigned int)h;
- (id)initWithDescriptor:(id)descriptor;
- (BOOL)applySettings:(id)settings;
- (unsigned int)displayID;
- (void)setModes:(NSArray *)modes;
- (id)initWithWidth:(unsigned int)w height:(unsigned int)h refreshRate:(double)r;
@end

static id g_virtualDisplay = nil;

unsigned int create_virtual_display(void) {
    if (g_virtualDisplay != nil) {
        return (unsigned int)[g_virtualDisplay displayID];
    }
    
    Class descClass = NSClassFromString(@"CGVirtualDisplayDescriptor");
    Class displayClass = NSClassFromString(@"CGVirtualDisplay");
    Class modeClass = NSClassFromString(@"CGVirtualDisplayMode");
    Class settingsClass = NSClassFromString(@"CGVirtualDisplaySettings");
    
    if (!descClass || !displayClass || !modeClass || !settingsClass) {
        return 0;
    }
    
    id descriptor = [[descClass alloc] init];
    [descriptor setQueue:dispatch_get_main_queue()];
    [descriptor setName:@"DexCast TV"];
    [descriptor setSizeInMillimeters:CGSizeMake(320, 200)];
    [descriptor setMaxPixelsWide:1920];
    [descriptor setMaxPixelsHigh:1080];
    // 0.9.3: macOS 27 refuses virtual displays with vendor/product ID 0.
    if ([descriptor respondsToSelector:@selector(setVendorID:)]) [descriptor setVendorID:0xEEEE];
    if ([descriptor respondsToSelector:@selector(setProductID:)]) [descriptor setProductID:0xDC02];
    if ([descriptor respondsToSelector:@selector(setSerialNum:)]) [descriptor setSerialNum:2];
    // 0.9.4: macOS 27.2.1 returns nil from initWithDescriptor: unless the descriptor has sRGB color primaries.
    if ([descriptor respondsToSelector:@selector(setWhitePoint:)]) [descriptor setWhitePoint:CGPointMake(0.3127, 0.3290)];
    if ([descriptor respondsToSelector:@selector(setRedPrimary:)]) [descriptor setRedPrimary:CGPointMake(0.6400, 0.3300)];
    if ([descriptor respondsToSelector:@selector(setGreenPrimary:)]) [descriptor setGreenPrimary:CGPointMake(0.3000, 0.6000)];
    if ([descriptor respondsToSelector:@selector(setBluePrimary:)]) [descriptor setBluePrimary:CGPointMake(0.1500, 0.0600)];
    
    id display = [[displayClass alloc] initWithDescriptor:descriptor];
    if (!display) {
        return 0;
    }
    
    id mode = [[modeClass alloc] initWithWidth:1920 height:1080 refreshRate:60.0];
    id settings = [[settingsClass alloc] init];
    [settings setModes:@[mode]];
    
    if (![display applySettings:settings]) {
        return 0;
    }
    
    g_virtualDisplay = display;
    return (unsigned int)[display displayID];
}

void destroy_virtual_display(void) {
    if (g_virtualDisplay != nil) {
        g_virtualDisplay = nil;
    }
}
