// Größe: a comment with UTF-8 before code
#import <Foundation/Foundation.h>
#include "local.h"
#define MAX_ITEMS 16

@protocol Shape <NSObject>
@required
- (double)area;
@optional
+ (instancetype)shapeWithName:(NSString *)name size:(CGFloat)size;
@end

@interface Point : NSObject <Shape>
@property (nonatomic, assign) double x;
- (instancetype)initWithX:(double)x y:(double)y;
@end

@interface Point (Debug)
- (NSString *)debugLabel;
@end

@implementation Point {
    int _count;
}

- (instancetype)initWithX:(double)x y:(double)y {
    self = [super init];
    if (self) {
        _x = x;
    }
    return self;
}

- (double)area {
    return 0.0;
}

+ (instancetype)shapeWithName:(NSString *)name size:(CGFloat)size {
    NSLog(@"héllo %@\n", name);
    return [[Point alloc] initWithX:size y:1.5];
}

@end

static int helper(int count) {
    for (int i = 0; i < count; i++) {}
    return MAX_ITEMS;
}
