//
//  file: TrafficMonitor.m
//  project: lulu (main app)
//  description: system-wide network traffic sampler
//

#import "TrafficMonitor.h"
#import "consts.h"

#import <net/if.h>
#import <net/route.h>
#import <sys/sysctl.h>
#import <os/log.h>

@import ObjectiveS;

//log handle
extern os_log_t logHandle;

//max samples kept for the graph (60 seconds at 1 Hz)
#define MAX_SAMPLES 60

//sampling interval (seconds)
#define SAMPLE_INTERVAL 1.0

//byte counters
typedef struct
{
    uint64_t upload;
    uint64_t download;
} TrafficCounters;

@implementation TrafficSample

//init
- (instancetype)initWithUpload:(uint64_t)uploadBytesPerSecond download:(uint64_t)downloadBytesPerSecond timestamp:(NSDate*)timestamp
{
    //super
    self = [super init];
    if(nil != self)
    {
        _uploadBytesPerSecond = uploadBytesPerSecond;
        _downloadBytesPerSecond = downloadBytesPerSecond;
        _timestamp = timestamp;
    }
    
    return self;
}

@end

@interface TrafficMonitor ()

//handler
@property(nonatomic, copy, readwrite, nullable) void (^handler)(TrafficSample* sample);

//samples
@property(nonatomic, copy, readwrite) NSArray<TrafficSample*>* samples;

//running flag
@property(nonatomic, assign, readwrite, getter=isRunning) BOOL running;

//sleep handle (Objective-S)
@property(nonatomic, strong, nullable) OSTaskHandle* sleepHandle;

//previous counters
@property(nonatomic, assign) TrafficCounters previousCounters;

//previous sample time
@property(nonatomic, strong, nullable) NSDate* previousDate;

//have previous sample?
@property(nonatomic, assign) BOOL hasPreviousSample;

@end

@implementation TrafficMonitor

//init
- (instancetype)init
{
    //super
    self = [super init];
    if(nil != self)
    {
        _samples = @[];
    }
    
    return self;
}

//read 64-bit interface byte counters (skipping loopback)
+ (TrafficCounters)readCounters
{
    //counters
    TrafficCounters counters = {0, 0};
    
    //mib
    int mib[6] = {CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0};
    
    //size
    size_t length = 0;
    
    //get size
    if(0 != sysctl(mib, 6, NULL, &length, NULL, 0))
    {
        return counters;
    }
    
    //alloc
    char* buffer = malloc(length);
    if(NULL == buffer)
    {
        return counters;
    }
    
    //get data
    if(0 != sysctl(mib, 6, buffer, &length, NULL, 0))
    {
        free(buffer);
        return counters;
    }
    
    //walk messages
    for(char* ptr = buffer; (ptr + sizeof(struct if_msghdr)) <= (buffer + length); )
    {
        //header
        struct if_msghdr* header = (struct if_msghdr*)ptr;
        if(0 == header->ifm_msglen)
        {
            break;
        }
        
        //interface info
        if( (RTM_IFINFO2 == header->ifm_type) &&
            (0 == (((struct if_msghdr2*)header)->ifm_flags & IFF_LOOPBACK)) )
        {
            //64-bit data
            struct if_data64* data = &((struct if_msghdr2*)header)->ifm_data;
            
            //download = received, upload = sent
            counters.download += data->ifi_ibytes;
            counters.upload += data->ifi_obytes;
        }
        
        //next
        ptr += header->ifm_msglen;
    }
    
    //free
    free(buffer);
    
    return counters;
}

//start sampling
- (void)startWithHandler:(void (^)(TrafficSample* sample))handler
{
    //stop existing
    [self stop];
    
    //dbg msg
    os_log_debug(logHandle, "starting network traffic monitor");
    
    //reset
    self.handler = handler;
    self.samples = @[];
    self.previousDate = nil;
    self.hasPreviousSample = NO;
    self.running = YES;
    
    //first sample
    [self sample];
    
    //schedule next
    [self scheduleNext];
    
    return;
}

//stop sampling
- (void)stop
{
    //not running?
    if(YES != self.running)
    {
        return;
    }
    
    //dbg msg
    os_log_debug(logHandle, "stopping network traffic monitor");
    
    //stop
    self.running = NO;
    self.handler = nil;
    
    //cancel pending sleep
    [self.sleepHandle cancel];
    self.sleepHandle = nil;
    
    return;
}

//schedule next sample
// uses Objective-S's Swift concurrency bridge (OSTask sleep -> main actor block)
- (void)scheduleNext
{
    //not running?
    if(YES != self.running)
    {
        return;
    }
    
    //weak self
    __weak typeof(self) weakSelf = self;
    
    //sleep, then sample
    self.sleepHandle = [OSTask sleep:SAMPLE_INTERVAL completion:^{
        [weakSelf tick];
    }];
    
    return;
}

//tick
- (void)tick
{
    //not running?
    if(YES != self.running)
    {
        return;
    }
    
    //sample
    [self sample];
    
    //schedule next
    [self scheduleNext];
    
    return;
}

//take a sample
- (void)sample
{
    //now
    NSDate* now = [NSDate date];
    
    //counters
    TrafficCounters counters = [TrafficMonitor readCounters];
    
    //rates
    uint64_t uploadRate = 0;
    uint64_t downloadRate = 0;
    
    //compute rate from previous sample
    if(YES == self.hasPreviousSample)
    {
        //elapsed
        NSTimeInterval elapsed = [now timeIntervalSinceDate:self.previousDate];
        if(elapsed > 0)
        {
            //deltas (guard against counter resets)
            uint64_t uploadDelta = (counters.upload >= self.previousCounters.upload) ? (counters.upload - self.previousCounters.upload) : 0;
            uint64_t downloadDelta = (counters.download >= self.previousCounters.download) ? (counters.download - self.previousCounters.download) : 0;
            
            //rates
            uploadRate = (uint64_t)((double)uploadDelta / elapsed);
            downloadRate = (uint64_t)((double)downloadDelta / elapsed);
        }
    }
    
    //save state
    self.previousCounters = counters;
    self.previousDate = now;
    self.hasPreviousSample = YES;
    
    //create sample
    TrafficSample* sample = [[TrafficSample alloc] initWithUpload:uploadRate download:downloadRate timestamp:now];
    
    //append to history
    NSMutableArray<TrafficSample*>* samples = [self.samples mutableCopy];
    [samples addObject:sample];
    while(samples.count > MAX_SAMPLES)
    {
        [samples removeObjectAtIndex:0];
    }
    self.samples = samples;
    
    //invoke handler
    if(nil != self.handler)
    {
        self.handler(sample);
    }
    
    return;
}

@end
