// Build-time drawing of the Dock icon using AppKit points.
#import <AppKit/AppKit.h>

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc != 2) return 1;
        NSImage *image = [[NSImage alloc] initWithSize:NSMakeSize(1024,1024)];
        [image lockFocus];
        NSBezierPath *base = [NSBezierPath bezierPathWithRoundedRect:NSMakeRect(100,100,824,824)
                                                              xRadius:186 yRadius:186];
        NSGradient *gradient = [[NSGradient alloc] initWithStartingColor:[NSColor colorWithSRGBRed:0.98 green:0.36 blue:0.35 alpha:1]
                                                            endingColor:[NSColor colorWithSRGBRed:0.85 green:0.04 blue:0.32 alpha:1]];
        [gradient drawInBezierPath:base angle:280];
        [NSColor.whiteColor setFill];
        NSBezierPath *body = [NSBezierPath bezierPathWithRoundedRect:NSMakeRect(310,205,404,614)
                                                              xRadius:56 yRadius:56];
        [body appendBezierPathWithRoundedRect:NSMakeRect(345,531,334,248) xRadius:23 yRadius:23];
        [body appendBezierPathWithOvalInRect:NSMakeRect(381,239,262,262)];
        [body appendBezierPathWithOvalInRect:NSMakeRect(463,321,98,98)];
        body.windingRule = NSWindingRuleEvenOdd;
        [body fill];
        NSBezierPath *waves = [NSBezierPath new];
        const CGFloat heights[] = {54,112,174,95,146,80,46};
        for (int i=0;i<7;i++) {
            CGFloat h = heights[i];
            [waves appendBezierPathWithRoundedRect:NSMakeRect(390+i*37,655-h/2,22,h) xRadius:11 yRadius:11];
        }
        [waves fill];
        [image unlockFocus];
        NSBitmapImageRep *bitmap = [NSBitmapImageRep imageRepWithData:image.TIFFRepresentation];
        NSData *png = [bitmap representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
        return [png writeToFile:@(argv[1]) atomically:YES] ? 0 : 1;
    }
}
