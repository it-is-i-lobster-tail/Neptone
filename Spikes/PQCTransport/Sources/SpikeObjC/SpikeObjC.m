#import "SpikeObjC.h"
NSString *SpikeCatchException(NS_NOESCAPE void (^block)(void)) {
    @try { block(); return nil; }
    @catch (NSException *e) { return [NSString stringWithFormat:@"%@: %@", e.name, e.reason]; }
}
