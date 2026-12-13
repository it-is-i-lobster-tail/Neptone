#import <Foundation/Foundation.h>
NS_ASSUME_NONNULL_BEGIN
/// Runs block, converting an Objective-C exception (e.g. AVAudioFile raising
/// on an unseekable file) into a returned description. Returns nil on success.
NSString * _Nullable SpikeCatchException(NS_NOESCAPE void (^block)(void));
NS_ASSUME_NONNULL_END
