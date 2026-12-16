//
//  file: TrafficMonitor.h
//  project: lulu (main app)
//  description: system-wide network traffic sampler (header)
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

//a single traffic sample
@interface TrafficSample : NSObject

//upload rate (bytes/sec)
@property(nonatomic, assign, readonly) uint64_t uploadBytesPerSecond;

//download rate (bytes/sec)
@property(nonatomic, assign, readonly) uint64_t downloadBytesPerSecond;

//timestamp
@property(nonatomic, strong, readonly) NSDate* timestamp;

//init
- (instancetype)initWithUpload:(uint64_t)uploadBytesPerSecond download:(uint64_t)downloadBytesPerSecond timestamp:(NSDate*)timestamp;

@end

//samples system-wide interface byte counters once per second
@interface TrafficMonitor : NSObject

//latest samples (oldest first, capped at 60)
@property(nonatomic, copy, readonly) NSArray<TrafficSample*>* samples;

//running flag
@property(nonatomic, assign, readonly, getter=isRunning) BOOL running;

//start sampling (handler is invoked on the main thread for each sample)
- (void)startWithHandler:(void (^)(TrafficSample* sample))handler;

//stop sampling
- (void)stop;

@end

NS_ASSUME_NONNULL_END
